import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/services/auth_service.dart';
import 'package:microlab/services/battery_service.dart';
import 'package:microlab/services/foreground_service.dart';
import 'package:microlab/models/technician_booking.dart';
import 'technician_booking_detail_screen.dart';
import 'technician_history_screen.dart';
import 'technician_profile_screen.dart';
import 'booking_request_overlay.dart';
import 'package:microlab/services/booking_notification_service.dart';
import 'technician_active_job_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/utils/booking_day.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';
import 'package:microlab/widgets/tech/tech_summary_cards.dart';
import 'package:microlab/services/socket_service.dart';
import 'package:microlab/screens/shared/onboarding_screen.dart';
import 'package:url_launcher/url_launcher.dart';

// ─── Technician Dashboard Screen ──────────────────────────────────────────────

class TechnicianDashboardScreen extends StatefulWidget {
  final String mobile;
  const TechnicianDashboardScreen({super.key, required this.mobile});

  @override
  State<TechnicianDashboardScreen> createState() =>
      _TechnicianDashboardScreenState();
}

class _TechnicianDashboardScreenState extends State<TechnicianDashboardScreen>
    with WidgetsBindingObserver {
  int _selectedIndex = 0;

  // Mock bookings — replace with GET /api/technician/bookings
  late List<TechnicianBooking> _bookings;

  StreamSubscription<SocketBooking>? _bookingRequestSub;
  StreamSubscription<SocketBooking>? _bookingNotifAcceptSub;
  StreamSubscription<int>? _iosBookingTapSub;
  StreamSubscription<String>? _preferredAssignmentSub;
  bool _overlayOpen = false;
  int  _sessionRequestCount = 0;

  // Availability — technician starts Offline after login
  bool _isOnline = false;
  bool _isTogglingOnline = false;
  bool _isRefreshing = false;
  int _summaryTick = 0;
  // Summary filter (Today / Yesterday / This Week …) — picks both the summary
  // counts and the booking cards below them.
  String _period = 'today';
  String _photoUrl = ''; // tech_photo saved at login, shown in the header avatar
  StreamSubscription<Position>? _locationSub;
  Timer? _refreshTimer;

  // ✅ FIXED: Cache pending bookings to avoid rebuilding on every access
  List<TechnicianBooking>? _cachedPending;

  @override
  void initState() {
    super.initState();
    _loadMockData();
    _loadHeaderPhoto();
    // Sync local flag from the singleton so that if this widget is recreated
    // (hot-reload, navigation stack rebuild) while the tech is already online,
    // incoming booking_request events are not silently dropped by the
    // !_isOnline guard in _listenToSocket.
    _isOnline = SocketService.instance.isAvailable;
    if (_isOnline) _startLocationStream();
    _listenToSocket();
    _checkNotificationPendingAccept();
    WidgetsBinding.instance.addObserver(this);
    // If the app was killed while the tech was online, restore their online
    // state silently — same as Uber/Rapido auto-reconnect on cold start.
    if (!_isOnline) _checkAndRestoreOnlineState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;

    debugPrint('[LIFECYCLE] App resumed from background');

    // 1. Reconnect socket if it dropped while suspended.
    //    socket.io has its own backoff retry, but triggering reconnect
    //    immediately gives a faster recovery after the screen unlocks.
    if (!SocketService.instance.isConnected) {
      debugPrint('[LIFECYCLE] Socket disconnected — reconnecting immediately');
      SocketService.instance.reconnect();
    } else {
      debugPrint('[LIFECYCLE] Socket Connected ✓');
    }

    // 2. If the technician was online but OEM battery management killed the
    //    foreground service while the screen was off, restart it silently.
    //    The technician's online status is still stored in SocketService,
    //    so the socket reconnect above will re-emit technician_online.
    if (_isOnline && !kIsWeb) {
      ForegroundService.instance.isRunning.then((running) {
        if (!running && mounted) {
          debugPrint('[LIFECYCLE] Foreground Service Stopped by OEM — restarting...');
          ForegroundService.instance.start().then((ok) {
            debugPrint('[LIFECYCLE] Service restart: ${ok ? "Success ✓" : "Failed ❌"}');
          });
        } else {
          debugPrint('[LIFECYCLE] Service Running ✓');
        }
      });
    }

    // 3. If a booking arrived while the screen was off, a notification was shown
    //    but the overlay never appeared. Now that the tech is back in the app
    //    (via app icon, not the notification), show the overlay so they can
    //    still Accept or Decline within the 40-second server window.
    //    First drain any booking the FCM background isolate persisted to
    //    SharedPreferences — that isolate cannot write to main-isolate memory.
    BookingNotificationService.instance
        .checkAndSetFcmPendingBooking()
        .then((_) => _showPendingBackgroundBooking());
  }

  void _showPendingBackgroundBooking() {
    if (!mounted || _overlayOpen || !_isOnline) return;
    final booking =
        BookingNotificationService.instance.consumePendingBackgroundBooking();
    if (booking == null) return;

    // The booking may have already timed out or been accepted by another
    // technician while this device was offline/killed — booking_cancelled only
    // reaches a live socket, so a killed app never received it. Verify with the
    // server before resurfacing a possibly-stale request.
    _verifyAndShowPendingBooking(booking);
  }

  Future<void> _verifyAndShowPendingBooking(SocketBooking booking) async {
    // Opened from a notification, the socket is often still reconnecting
    // (always on iOS, where the background app is suspended). Give it a moment
    // instead of treating the request as stale straight away.
    if (!SocketService.instance.isConnected) {
      try {
        await SocketService.instance.onConnected
            .firstWhere((connected) => connected)
            .timeout(const Duration(seconds: 10));
      } catch (_) {/* still offline — checkPendingBooking reports stale */}
      if (!mounted) return;
    }
    final stillPending = await SocketService.instance.checkPendingBooking(
      bookingId:    booking.bookingId,
      technicianId: SocketService.instance.userId,
    );
    if (!mounted || _overlayOpen || !_isOnline) return;
    if (!stillPending) {
      debugPrint('[LIFECYCLE] Pending booking #${booking.bookingId} — stale (already resolved), discarding');
      BookingNotificationService.instance.cancelBookingNotification(booking.bookingId);
      return;
    }

    debugPrint('[LIFECYCLE] Pending booking #${booking.bookingId} — showing overlay');
    // Dismiss the notification since the overlay now takes over as the primary UI.
    BookingNotificationService.instance
        .cancelBookingNotification(booking.bookingId);

    _overlayOpen = true;
    _sessionRequestCount++;
    ForegroundService.instance.updateText('New booking request');
    BookingNotificationService.instance.markOverlayHandling(booking.bookingId);
    showBookingRequestOverlay(context, booking, _sessionRequestCount)
        .then((accepted) {
      _overlayOpen = false;
      BookingNotificationService.instance
          .clearOverlayHandling(booking.bookingId);
      if (!mounted) return;
      if (!accepted) {
        ForegroundService.instance.updateText('Ready for booking requests');
        return;
      }
      _onBookingAccepted(booking);
    });
  }

  // ── Online state restore (cold start) ────────────────────────────────────
  // Called from initState when the app was killed while the tech was online.
  // Reads the persisted flag and silently restores their online state —
  // same pattern Uber/Rapido use to reconnect automatically on cold start.
  Future<void> _checkAndRestoreOnlineState() async {
    final prefs     = await SharedPreferences.getInstance();
    final wasOnline = prefs.getBool('tech_is_online') ?? false;
    if (!wasOnline || !mounted) return;
    debugPrint('[RESTORE] was online before kill — auto-restoring');
    await _autoRestoreOnlineState();
  }

  Future<void> _autoRestoreOnlineState() async {
    if (!mounted) return;

    // Reconnect socket immediately; _handleTechnicianReconnect will re-emit
    // technician_online once connected because _isAvailable is still false
    // at this point — we call goOnline() below which sets it first.
    if (!SocketService.instance.isConnected) {
      SocketService.instance.reconnect();
    }

    if (!kIsWeb) {
      final running = await ForegroundService.instance.isRunning;
      if (!running) await ForegroundService.instance.start();
    }

    // Last-known position is instant (no GPS warm-up needed).
    // Falls back to a fresh low-accuracy fix with a 5 s timeout.
    Position? pos;
    try {
      pos = await Geolocator.getLastKnownPosition();
      pos ??= await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.low,
        ),
      ).timeout(const Duration(seconds: 5));
    } catch (_) {}

    if (!mounted) return;

    final lat = pos?.latitude  ?? 0.0;
    final lng = pos?.longitude ?? 0.0;

    SocketService.instance.goOnline(lat: lat, lng: lng);
    setState(() => _isOnline = true);
    _startLocationStream();
    debugPrint('[RESTORE] online restored  lat=$lat lng=$lng');
    // Retry pending background booking now that _isOnline is true.
    // addPostFrameCallback in _checkNotificationPendingAccept() ran earlier
    // while _isOnline was still false — this is the second attempt.
    _showPendingBackgroundBooking();
  }

  void _listenToSocket() {
    _bookingRequestSub =
        SocketService.instance.onBookingRequest.listen((booking) {
      if (!mounted || !_isOnline) return;

      // Already accepted here (or already in my jobs): a repeated request for
      // the same booking — no popup, no notification, no beep.
      if (SocketService.instance.acceptedBookingIds.contains(booking.bookingId) ||
          _bookings.any((b) => b.id == booking.bookingId.toString())) {
        debugPrint('[REQUEST] #${booking.bookingId} already accepted — repeated request ignored');
        BookingNotificationService.instance.cancelBookingNotification(booking.bookingId);
        return;
      }

      // Screen off / app backgrounded: show notification only (no overlay UI).
      // Also store the booking so if the tech opens the app via the app icon
      // (not the notification), didChangeAppLifecycleState can show the overlay.
      final isBackground =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused;
      if (isBackground) {
        BookingNotificationService.instance.setPendingBackgroundBooking(booking);
        BookingNotificationService.instance.showBookingNotification(booking);
        return;
      }

      // Foreground: show the in-app overlay for richer UX.
      if (_overlayOpen) return;
      _overlayOpen = true;
      _sessionRequestCount++;
      ForegroundService.instance.updateText('New booking request');
      // Prevent FCM onForeground from showing a duplicate notification
      // for the same booking while the overlay is open.
      BookingNotificationService.instance.markOverlayHandling(booking.bookingId);
      showBookingRequestOverlay(context, booking, _sessionRequestCount)
          .then((accepted) {
        _overlayOpen = false;
        BookingNotificationService.instance
            .clearOverlayHandling(booking.bookingId);
        if (!mounted) return;
        if (!accepted) {
          ForegroundService.instance.updateText('Ready for booking requests');
          return;
        }
        _onBookingAccepted(booking);
      });
    });

    // Accept events from notification taps (background / locked / killed states).
    _bookingNotifAcceptSub =
        BookingNotificationService.instance.onAccepted.listen((booking) {
      if (!mounted) return;
      _onBookingAccepted(booking);
    });

    // iOS: tapped the booking request alert while the app was in memory. The
    // booking is already pending — show the overlay now (verified with the
    // server first) instead of waiting for the next dispatch attempt.
    _iosBookingTapSub =
        BookingNotificationService.instance.onIosBookingTapped.listen((_) {
      if (mounted) _showPendingBackgroundBooking();
    });

    // Preferred assignment: booking already confirmed in DB — skip overlay,
    // just refresh the active bookings list and show a success banner.
    _preferredAssignmentSub =
        BookingNotificationService.instance.onPreferredAssignment.listen((displayNo) {
      if (!mounted) return;
      _loadActiveBookings();
      AppMessages.success(context, 'Booking #$displayNo assigned to you',
          duration: const Duration(seconds: 4));
    });

    // booking_cancelled is handled inside BookingRequestOverlay itself.
  }

  // Shared handler for a booking the technician just accepted — via overlay
  // OR via notification action button.
  void _onBookingAccepted(SocketBooking booking) {
    ForegroundService.instance.updateText('Booking assigned — en route');
    final alreadyLoaded =
        _bookings.any((b) => b.id == booking.bookingId.toString());
    if (!alreadyLoaded) {
      setState(() {
        _localJobChanges++;
        _bookings.insert(
          0,
          TechnicianBooking(
            id: booking.bookingId.toString(),
            patientId: booking.patientId,
            customerName: booking.patientName,
            customerPhone: booking.patientMobile,
            address: booking.patientAddress,
            city: '',
            pincode: '',
            date: DateTime.now(),
            timeSlot: 'ASAP',
            testNames: const ['Home Collection'],
            mode: 'Home Collection',
            status: 'Confirmed',
            isVip: false,
            docRequired: booking.docRequired,
            docVerified: false,
            serviceChargePaid: 0,
            testsTotal: 0,
            assignedAt: DateTime.now(),
            patientLat: booking.patientLat,
            patientLng: booking.patientLng,
            hospital: booking.hospital,
            bookingRef: booking.bookingRef,
            referenceNo: booking.referenceNo,
          ),
        );
        _cachedPending = null;
      });
    }
    if (!mounted) return;
    AppMessages.success(context, 'Booking #${booking.displayNo} accepted — start when ready',
        duration: const Duration(seconds: 3));
  }

  // Called in initState() to handle any notification action that fired during
  // main() — before runApp() — while the dashboard widget wasn't built yet.
  //
  // Two cases handled here:
  //   1. Accept button tapped on a killed-app notification → _onBookingAccepted
  //   2. Body tapped on a killed-app notification → show overlay (same as
  //      _showPendingBackgroundBooking but scheduled via addPostFrameCallback
  //      because the widget tree isn't ready yet in initState)
  void _checkNotificationPendingAccept() {
    // Case 1 — Accept button tapped on a killed-app notification.
    // Socket is not connected yet — defer and emit booking_accepted once
    // the socket is ready, then update the dashboard UI.
    final pendingAccept =
        BookingNotificationService.instance.consumePendingAccept();
    if (pendingAccept != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _emitAcceptThenHandle(pendingAccept);
      });
    }

    // Case 2 — Body tap (or background booking pending from a previous session).
    // addPostFrameCallback defers until after the first frame so context and
    // Navigator are ready for showBookingRequestOverlay().
    // Drain FCM-isolate prefs first — background isolate writes there, not to
    // main-isolate memory, so we must promote it before showing the overlay.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await BookingNotificationService.instance.checkAndSetFcmPendingBooking();
      if (mounted) _showPendingBackgroundBooking();
    });
  }

  // Emit booking_accepted to the server then update the dashboard UI.
  // Called when the tech tapped Accept on a killed-app FCM notification.
  // The socket may not be connected yet — waits for it if needed.
  void _emitAcceptThenHandle(SocketBooking booking) {
    void emit() {
      SocketService.instance.emitBookingAccepted(
        bookingId:          booking.bookingId,
        technicianId:       SocketService.instance.userId,
        technicianName:     SocketService.instance.userName,
        sessionId:          SocketService.instance.sessionId,
        isAppointmentBased: booking.appointmentTime != null,
      );
    }

    if (SocketService.instance.isConnected) {
      emit();
      _onBookingAccepted(booking);
    } else {
      // Socket still connecting — emit as soon as it is ready.
      SocketService.instance.onConnected
          .where((connected) => connected)
          .take(1)
          .listen((_) {
        if (!mounted) return;
        emit();
        _onBookingAccepted(booking);
      });
    }
  }

  void _loadMockData() {
    _bookings = [];
    _loadActiveBookings();
    _refreshTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted && !_isRefreshing) _loadActiveBookings();
    });
  }

  // A failed load (pull, 60 s timer, live event) keeps the cards and says so
  // once until the next success (utils/refresh_helper.dart). Until a load has
  // succeeded, an empty list means "not known", not "no jobs".
  final _refresh = KeepDataRefresh();
  bool _jobsLoaded = false;
  bool _jobsFailed = false; // no load has succeeded and the last one failed
  // Loads can overlap (pull, timer, live event): a reply is not shown when a
  // later request was already answered, nor when a job was accepted, started
  // or finished here after it was asked for.
  int _loadsStarted = 0;
  int _lastShownLoad = 0;
  int _localJobChanges = 0;

  Future<void> _loadActiveBookings() async {
    if (!mounted) return;
    final ok = await _refresh.run(
      context: context,
      hasData: _jobsLoaded,
      load: _fetchActiveBookings,
      onEmptyError: (_) => setState(() => _jobsFailed = true),
    );
    if (ok && mounted && !_jobsLoaded) setState(() { _jobsLoaded = true; _jobsFailed = false; });
  }

  Future<void> _retryJobs() {
    setState(() => _jobsFailed = false); // back to loading
    return _manualRefresh();
  }

  Future<void> _fetchActiveBookings() async {
    final load    = ++_loadsStarted;
    final changes = _localJobChanges;
    debugPrint('\n🔵 [ACTIVE-BOOKINGS] ── starting load ──');
    try {
      final prefs  = await SharedPreferences.getInstance();
      final techId = prefs.getInt('user_id') ?? 0;
      final token  = prefs.getString('auth_token') ?? '';
      debugPrint('   techId=$techId  token=${token.isEmpty ? "EMPTY" : token.substring(0, token.length.clamp(0, 12))}...');

      if (techId == 0) {
        debugPrint('🔴 [ACTIVE-BOOKINGS] techId=0 — session missing, aborting');
        throw const RefreshFailed('no technician id');
      }

      final baseUrl = AppConstants.serverUrl.endsWith('/')
          ? AppConstants.serverUrl.substring(0, AppConstants.serverUrl.length - 1)
          : AppConstants.serverUrl;
      final url = '$baseUrl/api/technicians/$techId/active-bookings';
      debugPrint('   GET $url');

      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 8));

      debugPrint('   status=${res.statusCode}  bodyLen=${res.body.length}');
      debugPrint('   body=${res.body.substring(0, res.body.length.clamp(0, 400))}');

      if (!mounted) {
        debugPrint('🔴 [ACTIVE-BOOKINGS] widget unmounted — skipping setState');
        return;
      }
      if (res.statusCode != 200) {
        debugPrint('🔴 [ACTIVE-BOOKINGS] non-200 status=${res.statusCode} — route may not exist on VPS yet');
        throw RefreshFailed('HTTP ${res.statusCode}');
      }

      if (load < _lastShownLoad) return; // a newer list is on screen
      if (changes != _localJobChanges) {
        // The next pull or timer brings the list; only the very first one is
        // asked for again now, as the other jobs are not on screen yet.
        debugPrint('   list changed here meanwhile — reply ignored');
        if (!_jobsLoaded) return _fetchActiveBookings();
        return;
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      _lastShownLoad = load;
      final rows = body['data'] as List<dynamic>? ?? [];
      debugPrint('   parsed rows=${rows.length}');

      if (rows.isEmpty) {
        debugPrint('   ℹ️  0 active bookings in DB for techId=$techId');
        // Clear the cards too — the last job may have just been finished.
        if (mounted) setState(() { _bookings = []; _cachedPending = null; });
        return;
      }

      setState(() {
        _bookings = rows.map((r) {
          final map = r as Map<String, dynamic>;
          final dateStr = map['collection_date'] as String?;
          final date = dateStr != null
              ? (DateTime.tryParse(dateStr)?.toLocal() ?? DateTime.now())
              : DateTime.now();
          final cs = map['collection_status'] as String? ?? '';
          // 'handed_to_lab_pending'/'handed_to_lab' both map to the same
          // 'Handed to Lab' journey-step label — that's the exact status
          // string TechnicianBookingDetailScreen's _journeySteps list uses
          // for its final step (technician_booking_detail_screen.dart), so
          // reopening a submitted-but-not-yet-admin-verified booking still
          // resolves to a valid step index there instead of silently
          // falling through to 'Confirmed'.
          final status = cs == 'en_route'             ? 'Journey Started'
              : cs == 'arrived'             ? 'Destination Reached'
              : cs == 'collection_started'  ? 'Collection Started'
              : cs == 'collected'           ? 'Sample Collected'
              : cs == 'sample_collected'    ? 'Sample Collected'
              : cs == 'otp_verified'        ? 'OTP Verified'
              : cs == 'handed_to_lab_pending' ? 'Handed to Lab'
              : cs == 'handed_to_lab'         ? 'Handed to Lab'
              : 'Confirmed';
          debugPrint('   → booking_id=${map['booking_id']} status=$cs → $status  patient=${map['patient_name']}');
          return TechnicianBooking(
            id:                map['booking_id']?.toString() ?? '',
            bookingRef:        map['booking_ref']        as String?,
            referenceNo:       map['reference_no']       as String?,
            collectionNotes:   map['collection_notes']   as String?,
            patientId:         int.tryParse(map['patient_id']?.toString() ?? ''),
            customerName:      (map['patient_name']       as String? ?? 'Patient').toUpperCase(),
            customerPhone:     map['patient_mobile']     as String? ?? '',
            address:           map['collection_address'] as String? ?? '',
            city:              map['city']               as String? ?? '',
            pincode:           map['postal_code']        as String? ?? '',
            date:              date,
            timeSlot:          (map['slot_time_formatted'] as String?) ??
                               (map['slot_label']         as String?) ?? '—',
            testNames:         const ['Home Collection'],
            mode:              'Home Collection',
            status:            status,
            docRequired:       map['doc_required'] == 1,
            docVerified:       map['doc_verified'] == 1,
            serviceChargePaid: 0,
            testsTotal:        double.tryParse(map['amount_paid']?.toString() ?? '') ?? 0,
            amountPaid:        double.tryParse(map['booking_amount_paid']?.toString() ?? '') ?? 0.0,
            paymentStatus:     map['payment_status'] as String? ?? 'pending',
            assignedAt:        date,
            visitGroupId:      map['visit_group_id'] as String?,
            patientLat:        double.tryParse(map['patient_lat']?.toString() ?? ''),
            patientLng:        double.tryParse(map['patient_lng']?.toString() ?? ''),
          );
        }).toList();
        _cachedPending = null;
      });
      debugPrint('✅ [ACTIVE-BOOKINGS] _bookings=${_bookings.length}  _pending=${_pending.length}');
    } catch (e, st) {
      debugPrint('🔴 [ACTIVE-BOOKINGS] EXCEPTION type=${e.runtimeType}  msg=$e');
      debugPrint('   stacktrace: ${st.toString().split('\n').take(4).join(' | ')}');
      rethrow;
    }
  }

  // Pull, Retry, and after a reschedule. Asked for while one is running, one
  // more runs after it: the running one may be older than the reschedule.
  Future<void> _manualRefresh() => _manualQueue.request();
  late final _manualQueue = RefreshQueue(_runManualRefresh);

  Future<void> _runManualRefresh() async {
    if (!mounted) return;
    setState(() => _isRefreshing = true);
    await _loadActiveBookings();
    if (mounted) setState(() { _isRefreshing = false; _summaryTick++; });
  }

  // Same photo source as the Profile tab (tech_photo, saved at login).
  Future<void> _loadHeaderPhoto() async {
    final prefs = await SharedPreferences.getInstance();
    final photo = prefs.getString('tech_photo') ?? '';
    if (mounted && photo != _photoUrl) setState(() => _photoUrl = photo);
  }

  // ── Header pieces ────────────────────────────────────────────────────────────
  String get _techName => SocketService.instance.userName.trim();

  Widget _headerInitials() {
    final initials = _techName.split(RegExp(r'\s+')).take(2)
        .map((w) => w.isNotEmpty ? w[0] : '').join().toUpperCase();
    return Container(
      width: 44,
      height: 44,
      color: AppColors.brandGreenSurface,
      alignment: Alignment.center,
      child: initials.isEmpty
          ? const Icon(Icons.person, color: AppColors.brandGreen, size: 24)
          : Text(initials,
              style: const TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
    );
  }

  Widget _headerAvatar() => Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 1.5),
        ),
        child: ClipOval(
          child: _photoUrl.isNotEmpty
              ? Image.network(
                  resolveTechPhotoUrl(_photoUrl),
                  width: 44,
                  height: 44,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => _headerInitials(),
                )
              : _headerInitials(),
        ),
      );

  // Same look as the customer home header's logout button.
  Widget _headerLogoutButton() => Material(
        color: Colors.white.withValues(alpha: 0.16),
        shape: CircleBorder(
            side: BorderSide(color: Colors.white.withValues(alpha: 0.35))),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: _confirmLogout,
          child: const Tooltip(
            message: 'Logout',
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(Icons.logout_rounded, color: Colors.white, size: 22),
            ),
          ),
        ),
      );

  // Same confirmation as the Profile tab's logout; same logout flow.
  Future<void> _confirmLogout() async {
    final confirmed = await showTechConfirm(
      context,
      icon: Icons.logout_rounded,
      title: 'Logout?',
      message: 'Are you sure you want to logout from MicroLab?',
      confirmLabel: 'Logout',
      destructive: true,
    );
    if (confirmed == true) _handleLogout();
  }

  // Pull-down refresh for the non-list states (empty / offline), so the
  // gesture works on every Home state now that the header button is gone.
  Widget _pullToRefresh(Widget child) => RefreshIndicator(
        onRefresh: _manualRefresh,
        color: AppColors.brandGreen,
        child: LayoutBuilder(
          builder: (_, c) => SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: c.maxHeight),
              child: Center(child: child),
            ),
          ),
        ),
      );

  // ── Online / Offline toggle ────────────────────────────────────────────────

  Future<void> _toggleAvailability() async {
    if (_isTogglingOnline) return;
    setState(() => _isTogglingOnline = true);

    try {
      if (_isOnline) {
        _stopLocationStream();
        SocketService.instance.goOffline();
        // Stop the foreground service — Android can now manage the process
        // normally. No web implementation exists for this plugin.
        if (!kIsWeb) {
          await ForegroundService.instance.stop();
        }
        if (mounted) setState(() => _isOnline = false);
      } else {
        // ── PERMISSION ORDER IS CRITICAL ─────────────────────────────────
        //
        // Android 12+ throws ForegroundServiceStartNotAllowedException if
        // startForegroundService() is called while the app is in the background.
        // Samsung's BBA2 component also blocks service starts for ~4 seconds
        // after the activity returns from any OS Settings page.
        //
        // Two types of permission UX:
        //   IN-APP DIALOG  — system overlay, Activity stays in foreground → safe BEFORE start()
        //   SETTINGS PAGE  — Activity goes to background → MUST be AFTER start()
        //
        // CORRECT ORDER (matches Uber Driver / Rapido Captain architecture):
        //   1. Foreground location permission   — in-app dialog ✓
        //   2. Notification permission          — in-app dialog ✓
        //   3. Standard battery exemption       — in-app popup ✓ (once per denial)
        //   4. OEM battery guide                — in-app sheet ✓ (once per install)
        //   5. Get GPS position                 — no dialog ✓
        //   6. startWithRetry()                 — service FIRST, up to 3 attempts ✓
        //        └── if all fail: stay OFFLINE, show error dialog with Retry/Settings
        //   7. goOnline() + setState            — ONLY after service confirmed RUNNING ✓
        //   8. _startLocationStream()
        //   9. Background location              — opens Settings, service already running ✓

        // ── Step 1: Foreground location permission ────────────────────────
        debugPrint('[TOGGLE] checking foreground location permission');
        var permission = await Geolocator.checkPermission();
        if (permission == LocationPermission.denied) {
          permission = await Geolocator.requestPermission();
        }
        if (permission == LocationPermission.denied ||
            permission == LocationPermission.deniedForever) {
          debugPrint('[TOGGLE] location denied — cannot go online');
          if (mounted) {
            AppMessages.error(context, 'Location permission is required to go online');
          }
          return;
        }

        // ── Step 2: Notification permission (Android 13+) ─────────────────
        // Shows an in-app overlay dialog — does NOT open Settings, so the
        // activity stays in the foreground the whole time. Safe to do before start().
        if (!kIsWeb) {
          debugPrint('[TOGGLE] checking notification permission');
          var notifStatus = await Permission.notification.status;
          debugPrint('[TOGGLE] notification status=$notifStatus');
          if (notifStatus.isDenied) {
            notifStatus = await Permission.notification.request();
            debugPrint('[TOGGLE] notification after request=$notifStatus');
          }
          if (notifStatus.isPermanentlyDenied && mounted) {
            AppMessages.warning(
              context,
              'Enable notifications in Settings → Apps → MicroLab → Notifications.',
              action: const SnackBarAction(
                label: 'Open Settings',
                textColor: Colors.white,
                onPressed: openAppSettings,
              ),
              duration: const Duration(seconds: 8),
            );
          }
        }

        // ── Step 3: Standard Android battery exemption ───────────────────
        // Shows "Stop optimising battery?" system popup (in-app overlay,
        // Activity stays in foreground). Shown only if not already granted.
        // MUST be before start() — Samsung kills the service within 5s
        // if the app is not in the battery exemption list.
        if (!kIsWeb) {
          await BatteryService.instance.ensureStandardExemption();
        }

        // ── Step 4: OEM battery guide (Samsung / Xiaomi / Oppo etc.) ─────
        // Shown ONCE per install. Instructs the technician to add MicroLab
        // to "Never sleeping apps" in their phone's battery settings.
        // This covers manufacturer restrictions that the standard Android
        // battery API cannot reach programmatically.
        if (!kIsWeb && mounted) {
          await BatteryService.instance.showOemGuideIfNeeded(context);
        }

        // ── Step 5: Get current GPS position ─────────────────────────────
        debugPrint('[TOGGLE] fetching GPS position');
        Position? pos;
        try {
          pos = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(accuracy: LocationAccuracy.medium),
          ).timeout(const Duration(seconds: 10));
          debugPrint('[TOGGLE] position: lat=${pos.latitude} lng=${pos.longitude}');
        } catch (_) {
          try {
            pos = await Geolocator.getLastKnownPosition();
            debugPrint('[TOGGLE] using last-known position: lat=${pos?.latitude} lng=${pos?.longitude}');
          } catch (_) {
            debugPrint('[TOGGLE] could not get position — proceeding with 0,0');
          }
        }

        // ── Step 6: Start foreground service ─────────────────────────────
        //
        // CRITICAL: Service MUST start successfully BEFORE the technician is
        // marked Online. If started after, a service failure leaves the tech
        // Online with no persistent notification and no protection against
        // the process being killed.
        //
        // startWithRetry() attempts up to 3 times (each up to 5s) before
        // giving up. Battery exemption is already granted in Steps 3-4 so
        // Samsung should allow the service to run.
        debugPrint('[TOGGLE] Foreground Service Starting...');
        final fgsStarted = await ForegroundService.instance.startWithRetry();

        if (!fgsStarted) {
          // All 3 attempts failed — technician stays OFFLINE.
          // Show a non-blocking dialog so the finally block can immediately
          // reset _isTogglingOnline (the dialog does not block the function).
          debugPrint('[TOGGLE] ❌ Service Failed — Technician stays OFFLINE');
          if (mounted) {
            showDialog<void>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => TechDialog(
                icon: Icons.error_outline_rounded,
                tone: TechTone.warning,
                centered: true,
                title: 'Cannot Go Online',
                message:
                  'The background service failed to start after 3 attempts.\n\n'
                  'Your phone\'s battery settings may be restricting MicroLab '
                  'from running in the background.\n\n'
                  'Open Battery Settings, find MicroLab, and set it to '
                  '"Unrestricted", then try again.',
                actions: [
                  TechButton.secondary(
                    icon: Icons.settings_outlined,
                    label: 'Battery Settings',
                    compact: true,
                    onPressed: () {
                      Navigator.pop(ctx);
                      ForegroundService.instance.openBatterySettings();
                    },
                  ),
                  TechButton(
                    icon: Icons.refresh_rounded,
                    label: 'Retry',
                    compact: true,
                    onPressed: () {
                      Navigator.pop(ctx);
                      // _isTogglingOnline is already false when this fires
                      // (the dialog is non-blocking — finally ran before the
                      // user had a chance to tap this button).
                      if (mounted) _toggleAvailability();
                    },
                  ),
                ],
              ),
            );
          }
          return; // ← stay OFFLINE, finally block resets _isTogglingOnline
        }

        // ── Step 7: Mark Online ────────────────────────────────────────────
        // Service is confirmed RUNNING. Now it is safe to go online.
        // The socket emits technician_online. UI switches to green.
        debugPrint('[TOGGLE] Foreground Notification Displayed ✓');
        SocketService.instance.goOnline(
          lat: pos?.latitude ?? 0.0,
          lng: pos?.longitude ?? 0.0,
        );
        if (mounted) setState(() => _isOnline = true);
        debugPrint('[TOGGLE] Socket Connected ✓ — Technician Online');

        // ── Step 8: Start GPS stream ──────────────────────────────────────
        _startLocationStream();
        debugPrint('[TOGGLE] Location Updates Started ✓');

        // ── Step 9: Background location permission ───────────────────────
        // Opens OS Settings on Android 11+ — app goes to background briefly.
        // Safe now because the service is RUNNING (confirmed in Step 6).
        if (!kIsWeb) {
          final bgStatus = await Permission.locationAlways.status;
          debugPrint('[TOGGLE] background location status=$bgStatus');
          if (!bgStatus.isGranted) {
            if (mounted) {
              AppMessages.info(context,
                  'Set location to "Allow all the time" for live tracking '
                  'when the screen is off.',
                  duration: const Duration(seconds: 4));
            }
            await Permission.locationAlways.request();
            debugPrint('[TOGGLE] background location after request='
                '${await Permission.locationAlways.status}');
          }
        }

      }
    } finally {
      if (mounted) setState(() => _isTogglingOnline = false);
    }
  }

  // Continuous GPS stream — fires automatically whenever the device moves 10+ metres.
  // Unlike a timer, this stream keeps delivering positions even when the screen is
  // locked, because the foreground service (Feature 1) keeps the Dart isolate alive.
  void _startLocationStream() {
    _locationSub?.cancel();
    _locationSub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        // Only emit when the technician has actually moved 10 metres —
        // avoids spamming the server with duplicate coordinates while stationary.
        distanceFilter: 10,
      ),
    ).listen(
      (pos) {
        if (!mounted || !_isOnline) return;
        SocketService.instance.emitIdleLocation(
          lat: pos.latitude,
          lng: pos.longitude,
        );
      },
      onError: (_) {}, // silently ignore location errors (GPS unavailable etc.)
    );
  }

  void _stopLocationStream() {
    _locationSub?.cancel();
    _locationSub = null;
  }

  Future<void> _handleLogout() async {
    // 1. Stop location, disconnect socket (emits technician_offline internally),
    //    and stop foreground service. flutter_foreground_task has no web
    //    implementation — calling it there throws MissingPluginException,
    //    which (unguarded) used to abort this whole function before the
    //    REST logout call below ever ran.
    _stopLocationStream();
    await SocketService.instance.disconnect();
    if (!kIsWeb) {
      await ForegroundService.instance.stop();
    }

    // 2. Read IDs before clearing prefs
    final prefs  = await SharedPreferences.getInstance();
    final techId = prefs.getInt('user_id')      ?? 0;
    final token  = prefs.getString('auth_token') ?? '';

    // 3. Call logout API — closes session + clears DB token. This is the
    // authoritative path for marking the technician offline server-side
    // (the socket emit above is best-effort and can race with the socket
    // teardown) — so a silent failure here would leave online_status stuck
    // at 'online'. Retry once before giving up, and log so a persistent
    // failure is at least diagnosable instead of invisible.
    if (techId > 0) {
      // ✅ FIXED: Ensure no double slash in URL
      final baseUrl = AppConstants.serverUrl.endsWith('/')
          ? AppConstants.serverUrl.substring(0, AppConstants.serverUrl.length - 1)
          : AppConstants.serverUrl;
      final logoutUri = Uri.parse('$baseUrl/api/technicians/$techId/logout');
      final logoutHeaders = {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      };

      var loggedOutServerSide = false;
      for (var attempt = 1; attempt <= 2 && !loggedOutServerSide; attempt++) {
        try {
          final res = await http
              .post(logoutUri, headers: logoutHeaders)
              .timeout(const Duration(seconds: 8));
          if (res.statusCode == 200) {
            loggedOutServerSide = true;
          } else {
            debugPrint('[_handleLogout] attempt $attempt failed — status=${res.statusCode} body=${res.body}');
          }
        } catch (e) {
          debugPrint('[_handleLogout] attempt $attempt ERROR: $e');
        }
      }
      if (!loggedOutServerSide) {
        debugPrint('[_handleLogout] giving up after 2 attempts — technician_id=$techId may remain online server-side until the staleness sweep catches it');
      }
    }

    // 4. Clear SharedPreferences
    await AuthService.logout();

    // 5. Navigate to login — dashboard is root so popUntil does nothing; replace instead
    if (mounted) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const OnboardingScreen()),
        (route) => false,
      );
    }
  }

  void _startJourney(TechnicianBooking booking) {
    // A booking for a later day can't be started yet (the Start button is
    // dimmed for it); say when it can.
    if (isAfterToday(booking.date)) {
      AppMessages.info(context,
          'This booking is for ${shortDayLabel(booking.date)}. You can start the journey on that day.');
      return;
    }
    final bookingId = int.tryParse(booking.id) ?? 0;

    // Immediately notify customer that tech is on the way, before the screen
    // opens and GPS warms up — otherwise customer sees "Connecting..." forever.
    if (bookingId > 0) {
      SocketService.instance.emitEnRoute(bookingId: bookingId);
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TechnicianActiveJobScreen(
          bookingId: bookingId,
          patientName: booking.customerName,
          patientMobile: booking.customerPhone,
          patientAddress: booking.address,
          patientLat: booking.patientLat,
          patientLng: booking.patientLng,
          hospital: booking.hospital,
          bookingRef: booking.bookingRef,
          referenceNo: booking.referenceNo,
          booking: booking,
          startInEnRoute: true, // Skip the redundant internal "Start Journey" button
        ),
      ),
    ).then((wasCompleted) {
      if (!mounted) return;
      if (wasCompleted == true) {
        // OTP verified → collection complete → remove card from dashboard
        setState(() {
          _finishedTick++;
          _localJobChanges++;
          _bookings.removeWhere((b) => b.id == booking.id);
          _cachedPending = null; // ✅ Invalidate cache
        });
        return;
      }
      // Tech exited mid-journey — keep card visible as "Journey Started"
      final idx = _bookings.indexWhere((b) => b.id == booking.id);
      if (idx != -1 && _bookings[idx].status == 'Confirmed') {
        setState(() {
          _localJobChanges++;
          _bookings[idx] = booking.withStatus('Journey Started');
          _cachedPending = null; // ✅ Invalidate cache
        });
      }
    });
  }

  // Re-opens the active job screen for a booking already in progress.
  // Does NOT re-emit emitEnRoute — customer already received it.
  void _resumeJourney(TechnicianBooking booking) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TechnicianActiveJobScreen(
          bookingId: int.tryParse(booking.id) ?? 0,
          patientName: booking.customerName,
          patientMobile: booking.customerPhone,
          patientAddress: booking.address,
          patientLat: booking.patientLat,
          patientLng: booking.patientLng,
          hospital: booking.hospital,
          bookingRef: booking.bookingRef,
          referenceNo: booking.referenceNo,
          booking: booking,
          startInEnRoute: true,
        ),
      ),
    ).then((wasCompleted) {
      if (wasCompleted == true && mounted) {
        setState(() {
          _finishedTick++;
          _localJobChanges++;
          _bookings.removeWhere((b) => b.id == booking.id);
          _cachedPending = null; // ✅ Invalidate cache
        });
      }
    });
  }

  // Every unfinished job, any date (the offline wall only shows when none).
  List<TechnicianBooking> get _allPending => _bookings
      .where((b) => !['Completed','Cancelled'].contains(b.status))
      .toList();

  // The cards on Home: unfinished jobs whose appointment date falls in the
  // summary filter's period, earliest appointment (date, then time) first.
  List<TechnicianBooking> get _pending {
    if (_cachedPending != null) return _cachedPending!;
    final range = TechSummaryCards.rangeOf(_period);
    bool inRange(DateTime d) {
      if (range == null) return true;
      final day = DateTime(d.year, d.month, d.day);
      return !day.isBefore(range.start) && !day.isAfter(range.end);
    }
    _cachedPending = _allPending.where((b) => inRange(b.date)).toList()
      ..sort((a, b) {
        final da = DateTime(a.date.year, a.date.month, a.date.day);
        final db = DateTime(b.date.year, b.date.month, b.date.day);
        final byDay = da.compareTo(db);
        return byDay != 0 ? byDay : _slotMinutes(a.timeSlot).compareTo(_slotMinutes(b.timeSlot));
      });
    return _cachedPending!;
  }

  // "06:15 PM" → minutes after midnight; anything else sorts last that day.
  static int _slotMinutes(String slot) {
    final m = RegExp(r'(\d{1,2}):(\d{2})\s*([AaPp][Mm])').firstMatch(slot);
    if (m == null) return 24 * 60;
    var h = int.parse(m.group(1)!) % 12;
    if (m.group(3)!.toUpperCase() == 'PM') h += 12;
    return h * 60 + int.parse(m.group(2)!);
  }

  void _setPeriod(String p) => setState(() {
        _period = p;
        _cachedPending = null;
      });

  void _callCustomer(String phone) {
    launchUrl(Uri.parse('tel:+91$phone'));
  }

  int _profileTick = 0; // bumped when the Profile tab opens → it reloads
  int _historyTick = 0; // the same for the History tab
  int _finishedTick = 0; // bumped when a job leaves this list → History is out of date

  // Tabs: 0 Home · 1 History · 2 Profile.
  static const _historyTab = 1;
  static const _profileTab = 2;

  void _onNavTap(int index) => setState(() {
        if (index == _profileTab && _selectedIndex != _profileTab) _profileTick++;
        if (index == _historyTab && _selectedIndex != _historyTab) _historyTick++;
        _selectedIndex = index;
      });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _bookingRequestSub?.cancel();
    _bookingNotifAcceptSub?.cancel();
    _iosBookingTapSub?.cancel();
    _preferredAssignmentSub?.cancel();
    _refreshTimer?.cancel();
    _stopLocationStream();
    if (_isOnline) {
      SocketService.instance.goOffline();
      // BUG FIX: stop() was missing here. If this widget is disposed without
      // the process dying (e.g. navigation stack fully popped), the foreground
      // notification would linger with no code behind it.
      // dispose() cannot be async so we fire-and-forget — acceptable because
      // if the process is also dying the service goes with it anyway.
      // No web implementation exists for this plugin.
      if (!kIsWeb) {
        ForegroundService.instance.stop();
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light.copyWith(statusBarColor: Colors.transparent),
      // Technician look for the dashboard and its tabs (schedule, history,
      // profile are embedded below).
      child: TechThemeScope(
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: _selectedIndex == 0
            ? PreferredSize(
                preferredSize: const Size.fromHeight(116),
                child: Container(
                  color: AppColors.brandGreen,
                  child: SafeArea(
                    bottom: false,
                    child: Stack(
                      children: [
                        Positioned(
                          right: -8,
                          top: 30,
                          child: Icon(Icons.science_outlined,
                              size: 110, color: Colors.white.withValues(alpha: 0.08)),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 12, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                          // Single-row header: photo + greeting + online toggle + logout.
                          // Refresh is pull-down on the list below.
                          Row(
                            children: [
                              _headerAvatar(),
                              const SizedBox(width: 12),
                              Expanded(
                                child: GestureDetector(
                                  onTap: () => _onNavTap(_profileTab),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        'Welcome, ${_techName.isNotEmpty ? _techName.split(RegExp(r"\s+")).first : "Phlebotomist"}!',
                                        style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 17,
                                            fontWeight: FontWeight.w700),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 2),
                                      const Text(
                                        'Keep up the great work!',
                                        style: TextStyle(color: Colors.white70, fontSize: 12),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              _isTogglingOnline
                                  ? const SizedBox(
                                      width: 20,
                                      height: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                        Transform.scale(
                                          scale: 0.78,
                                          child: Switch(
                                            value: _isOnline,
                                            onChanged: _isTogglingOnline
                                                ? null
                                                : (_) => _toggleAvailability(),
                                            activeThumbColor: Colors.greenAccent,
                                            activeTrackColor:
                                                Colors.greenAccent.withValues(alpha: 0.35),
                                            inactiveThumbColor: Colors.white54,
                                            inactiveTrackColor: Colors.white24,
                                          ),
                                        ),
                                          ],
                                        ),
                                        Text(
                                          _isOnline ? 'Online' : 'Offline',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: _isOnline ? Colors.greenAccent : Colors.white60,
                                          ),
                                        ),
                                      ],
                                    ),
                              const SizedBox(width: 8),
                              _headerLogoutButton(),
                            ],
                          ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : null,
        body: Stack(
          children: [
            IndexedStack(
              index: _selectedIndex,
              children: [
                // Show offline wall only when there are no pending jobs.
              // If the technician has pre-assigned bookings, show them with a
              // slim banner — new requests are still blocked while offline.
              // Not before the jobs are known: they could be waiting.
              !_isOnline && _allPending.isEmpty && _jobsLoaded
                    ? _pullToRefresh(_offlineState())
                    : Column(
                        children: [
                          if (!_isOnline) _offlineBanner(),
                          Expanded(
                            child: _pending.isEmpty
                                ? Column(children: [
                                    // Offline with no known jobs: no summary, as on
                                    // the offline screen that may follow.
                                    if (_isOnline || _allPending.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(TechSpace.lg, TechSpace.lg, TechSpace.lg, 0),
                                        child: _summaryCards(),
                                      ),
                                    Expanded(
                                      child: _jobsLoaded || _jobsFailed || _allPending.isNotEmpty
                                          ? _pullToRefresh(_jobsLoaded || _allPending.isNotEmpty
                                              ? _emptyState(_emptyListMessage(), Icons.calendar_today_outlined)
                                              : _jobsErrorState())
                                          : const TechJobListSkeleton(label: 'Loading your bookings'),
                                    ),
                                  ])
                                : RefreshIndicator(
                                    onRefresh: _manualRefresh,
                                    color: AppColors.brandGreen,
                                    child: ListView.builder(
                                      padding: const EdgeInsets.fromLTRB(TechSpace.lg, TechSpace.lg, TechSpace.lg, 100),
                                      itemCount: _pending.length + 1,
                                      itemBuilder: (_, idx) {
                                        if (idx == 0) {
                                          return Padding(
                                            padding: const EdgeInsets.only(bottom: TechSpace.lg),
                                            child: _summaryCards(),
                                          );
                                        }
                                        final i = idx - 1;
                                        return _PendingBookingCard(
                                        booking: _pending[i],
                                        onCall: () => _callCustomer(_pending[i].customerPhone),
                                        onStartCollection: () => _startJourney(_pending[i]),
                                        onResume: () => _resumeJourney(_pending[i]),
                                        onManage: () {
                                          final b = _pending[i];
                                          Navigator.push(context, MaterialPageRoute(
                                            builder: (_) => TechnicianBookingDetailScreen(
                                              booking: b,
                                              onNewBooking: (newBooking) {
                                                setState(() {
                                                  _localJobChanges++;
                                                  _bookings.insert(0, newBooking);
                                                  _cachedPending = null;
                                                });
                                                // Pull fresh list from server so the
                                                // 60-second timer doesn't wipe the injection
                                                _loadActiveBookings();
                                              },
                                            ),
                                          )).then((wasCompleted) {
                                            if (wasCompleted == true && mounted) {
                                              setState(() {
                                                _finishedTick++;
                                                _localJobChanges++;
                                                _bookings.removeWhere((bk) => bk.id == b.id);
                                                _cachedPending = null;
                                              });
                                            } else if (wasCompleted == kRescheduled && mounted) {
                                              // Technician moved it to another of their
                                              // times: show it at the new date/time.
                                              setState(() => _finishedTick++);
                                              _manualRefresh();
                                            }
                                          });
                                        },
                                      );
                                      },
                                    ),
                                  ),
                          ),
                        ],
                      ),
                // No Schedule tab: availability (slots) is set by admin only.
                SafeArea(
                    top: false,
                    bottom: false,
                    child: TechnicianHistoryScreen(
                      embedded: true,
                      mobile: widget.mobile,
                      refreshTick: _historyTick,
                      outdatedTick: _finishedTick,
                    )),
                SafeArea(
                    top: false,
                    bottom: false,
                    child: TechnicianProfileScreen(
                      embedded: true,
                      mobile: widget.mobile,
                      onLogout: () => _handleLogout(),
                      refreshTick: _profileTick,
                      // Name / photo edited: refresh the header ("Welcome, …" + avatar).
                      onProfileChanged: () {
                        if (mounted) setState(() {});
                        _loadHeaderPhoto();
                      },
                    )),
              ],
            ),
          ],
        ),
        bottomNavigationBar: Container(
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: TechColors.border)),
          ),
          child: BottomNavigationBar(
          currentIndex: _selectedIndex,
          onTap: _onNavTap,
          type: BottomNavigationBarType.fixed,
          selectedItemColor: TechColors.brand,
          unselectedItemColor: TechColors.textSecondary,
          backgroundColor: Colors.white,
          selectedLabelStyle:
              const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
          unselectedLabelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
          elevation: 0,
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.dashboard_outlined),
              activeIcon: Icon(Icons.dashboard),
              label: 'Home',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.history_outlined),
              activeIcon: Icon(Icons.history),
              label: 'History',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.person_outline_rounded),
              activeIcon: Icon(Icons.person_rounded),
              label: 'Profile',
            ),
          ],
          ),
        ),
      ),
      ),   // TechThemeScope
    );
  }

  Widget _offlineState() => Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const TechIconBadge(icon: Icons.wifi_off_rounded, tone: TechTone.neutral, size: 72),
              const SizedBox(height: TechSpace.lg),
              const Text('You are Offline', style: TechText.sectionTitle),
              const SizedBox(height: 6),
              const Text(
                'Toggle Online to start receiving bookings',
                style: TechText.bodySecondary,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: TechSpace.xxl),
              TechButton(
                onPressed: _isTogglingOnline ? null : _toggleAvailability,
                loading: _isTogglingOnline,
                icon: Icons.power_settings_new_rounded,
                label: 'Go Online',
                expand: false,
              ),
            ],
          ),
        ),
      );

  Widget _jobsErrorState() => TechErrorState(
        title: "Couldn't load your bookings",
        message: 'You may have bookings waiting. Check your internet and try again.',
        retryLabel: 'Retry',
        onRetry: _retryJobs,
      );

  Widget _emptyState(String msg, IconData icon) {
    // Jobs hidden by the filter: say so, so they aren't mistaken for gone.
    final elsewhere = _allPending.length - _pending.length;
    return TechEmptyState(
      icon: icon,
      title: msg,
      message: elsewhere > 0
          ? '$elsewhere pending ${elsewhere == 1 ? 'booking is' : 'bookings are'} on other dates — '
            'choose All Time in the filter to see ${elsewhere == 1 ? 'it' : 'them'}.'
          : 'New bookings assigned to you will appear here.',
    );
  }

  // Same widget in the empty and the list layout — the period lives here, so
  // switching between them keeps the chosen filter.
  Widget _summaryCards() => TechSummaryCards(
        refreshTick: _summaryTick,
        period: _period,
        onPeriodChanged: _setPeriod,
      );

  String _emptyListMessage() {
    if (_allPending.isEmpty) return 'No pending bookings';
    final label = TechSummaryCards.periods[_period] ?? 'Today';
    return _period == 'all' ? 'No pending bookings' : 'No bookings for $label';
  }

  Widget _offlineBanner() => Container(
        width: double.infinity,
        color: TechColors.warningSurface,
        padding: const EdgeInsets.fromLTRB(TechSpace.lg, 4, 4, 4),
        child: Row(
          children: [
            const Icon(Icons.wifi_off_rounded, size: 18, color: TechColors.warning),
            const SizedBox(width: TechSpace.sm),
            const Expanded(
              child: Text(
                'You are offline — new bookings paused. Toggle Online to receive requests.',
                style: TextStyle(fontSize: 13, color: TechColors.textPrimary, height: 1.35),
              ),
            ),
            TextButton(
              onPressed: _toggleAvailability,
              style: TextButton.styleFrom(foregroundColor: TechColors.warning),
              child: const Text('Go Online', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      );
}

// ─── Pending Booking Card ─────────────────────────────────────────────────────

class _PendingBookingCard extends StatelessWidget {
  final TechnicianBooking booking;
  final VoidCallback onCall;
  final VoidCallback onStartCollection;
  final VoidCallback onResume;
  final VoidCallback onManage;

  const _PendingBookingCard({
    required this.booking,
    required this.onCall,
    required this.onStartCollection,
    required this.onResume,
    required this.onManage,
  });

  Color get _statusColor {
    switch (booking.status) {
      case 'Confirmed':            return AppColors.brandGreen;
      case 'En Route':             return const Color(0xFF1565C0);
      case 'Journey Started':      return const Color(0xFF1565C0);
      case 'Arrived':              return const Color(0xFF6A1B9A);
      case 'Destination Reached':  return const Color(0xFF6A1B9A);
      case 'Collection Started':   return const Color(0xFFE65100);
      case 'Completed':            return AppColors.brandGreen;
      default:                     return const Color(0xFFE65100);
    }
  }

  IconData get _statusIcon {
    switch (booking.status) {
      case 'Confirmed':            return Icons.check_circle_outline;
      case 'En Route':             return Icons.directions_bike_rounded;
      case 'Journey Started':      return Icons.directions_bike_rounded;
      case 'Arrived':              return Icons.location_on_rounded;
      case 'Destination Reached':  return Icons.location_on_rounded;
      case 'Collection Started':   return Icons.science_outlined;
      default:                     return Icons.hourglass_top_rounded;
    }
  }

  // Short date for the time box: Today / Tomorrow / Yesterday / 3 Dec.
  String _formatDate(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final date = DateTime(d.year, d.month, d.day);
    final diff = date.difference(today).inDays;
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Tomorrow';
    if (diff == -1) return 'Yesterday';
    return d.year == now.year
        ? '${d.day} ${months[d.month]}'
        : '${d.day} ${months[d.month]} ${d.year}';
  }

  // Same rule as the Schedule tab's appointment card.
  String _partOfDay(DateTime d, String timeSlot) {
    final match = RegExp(r'^(\d{1,2}):').firstMatch(timeSlot);
    int hour = d.hour;
    if (match != null) hour = int.tryParse(match.group(1)!) ?? d.hour;
    final isPm = timeSlot.toUpperCase().contains('PM');
    if (isPm && hour != 12) hour += 12;
    if (!isPm && hour == 12) hour = 0;
    if (hour < 12) return 'Morning';
    if (hour < 16) return 'Afternoon';
    if (hour < 20) return 'Evening';
    return 'Night';
  }

  // Card layout follows the Schedule tab's "Today's Appointments" card:
  // time box | name, ref, address, chips | Manage + Start/Resume.
  @override
  Widget build(BuildContext context) {
    // Journey started but not completed.
    final isInProgress = booking.status == 'En Route' ||
                         booking.status == 'Journey Started' ||
                         booking.status == 'Arrived' ||
                         booking.status == 'Destination Reached' ||
                         booking.status == 'Collection Started';
    final isConfirmed = booking.status == 'Confirmed';
    // Booked for a later day: Start is dimmed until that day (a tap says when).
    final startLocked = isConfirmed && isAfterToday(booking.date);
    final ref = booking.numbersLabel;   // Booking No. · Ref No.
    final address = [booking.address, booking.city, booking.pincode]
        .where((s) => s.isNotEmpty).join(', ');

    return Padding(
      padding: const EdgeInsets.only(bottom: TechSpace.md),
      child: Material(
        color: TechColors.brandSurface,
        shape: RoundedRectangleBorder(
          borderRadius: TechRadius.lgAll,
          side: BorderSide(
            color: isInProgress ? _statusColor.withValues(alpha: 0.55) : AppColors.brandGreenLight,
            width: isInProgress ? 1.5 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onManage,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // ── Time box ──
              Container(
                width: 76,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(booking.timeSlot,
                      maxLines: 2,
                      style: const TextStyle(
                          fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
                  const SizedBox(height: 2),
                  Text(_partOfDay(booking.date, booking.timeSlot),
                      style: const TextStyle(fontSize: 10, color: AppColors.textSecondary)),
                  const SizedBox(height: 4),
                  Text(_formatDate(booking.date),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 10.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                ]),
              ),
              const SizedBox(width: 10),

              // ── Details ──
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Flexible(
                      child: Text(booking.customerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 13.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                    ),
                    if (booking.isVip) ...[
                      const SizedBox(width: 4),
                      const Icon(Icons.star_rounded, size: 16, color: Color(0xFFF59E0B)),
                    ],
                    const SizedBox(width: 6),
                    if (booking.customerPhone.isNotEmpty) _CallButton(onTap: onCall),
                  ]),
                  if (ref.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Row(children: [
                      const Icon(Icons.tag_rounded, size: 13, color: AppColors.textSecondary),
                      const SizedBox(width: 3),
                      // Both numbers on one line; shrinks rather than cutting the Ref No.
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(ref,
                              maxLines: 1,
                              style: const TextStyle(
                                  fontSize: 11.5, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
                        ),
                      ),
                    ]),
                  ],
                  if (address.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Icon(Icons.location_on_outlined, size: 13, color: AppColors.textSecondary),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(address,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
                      ),
                    ]),
                  ],
                  const SizedBox(height: 6),
                  Wrap(spacing: 6, runSpacing: 4, children: [
                    _StatusPill(label: booking.status, icon: _statusIcon, color: _statusColor),
                    // docVerified means "a prescription was uploaded" (customer
                    // or technician), not "verified".
                    if (booking.docVerified)
                      const _StatusPill(
                          label: 'Prescription uploaded',
                          icon: Icons.check_circle_outline_rounded,
                          color: AppColors.brandGreen)
                    else if (booking.docRequired)
                      const _StatusPill(
                          label: 'Prescription required',
                          icon: Icons.description_outlined,
                          color: Color(0xFFE65100)),
                  ]),
                ]),
              ),
              const SizedBox(width: 8),

              // ── Actions ──
              SizedBox(
                width: 84,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  _CardAction(
                    label: 'Manage',
                    icon: Icons.edit_note_rounded,
                    onTap: onManage,
                    filled: false,
                  ),
                  if (isConfirmed || isInProgress) ...[
                    const SizedBox(height: 6),
                    _CardAction(
                      label: isConfirmed ? 'Start' : 'Resume',
                      icon: Icons.directions_bike_rounded,
                      onTap: isConfirmed ? onStartCollection : onResume,
                      filled: true,
                      dimmed: startLocked,
                    ),
                  ],
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

// Round call button beside the customer name.
class _CallButton extends StatelessWidget {
  final VoidCallback onTap;
  const _CallButton({required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white,
        shape: const CircleBorder(side: BorderSide(color: AppColors.brandGreenLight)),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: const Tooltip(
            message: 'Call customer',
            child: SizedBox(
              width: 32,
              height: 32,
              child: Icon(Icons.phone_rounded, size: 17, color: AppColors.brandGreen),
            ),
          ),
        ),
      );
}

// Small coloured chip (status / prescription).
class _StatusPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  const _StatusPill({required this.label, required this.icon, required this.color});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: color)),
          ),
        ]),
      );
}

// Compact button for the card's right-side action column.
class _CardAction extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool filled;
  // Greyed out: not available yet (still tappable, to say why).
  final bool dimmed;
  const _CardAction({
    required this.label,
    required this.icon,
    required this.onTap,
    required this.filled,
    this.dimmed = false,
  });

  @override
  Widget build(BuildContext context) {
    // Locked look: a quiet outlined button with a lock, no filter tricks.
    final fg = dimmed ? TechColors.textHint : (filled ? Colors.white : TechColors.brand);
    return Material(
      color: dimmed ? TechColors.surfaceMuted : (filled ? TechColors.brand : Colors.white),
      shape: RoundedRectangleBorder(
        borderRadius: TechRadius.mdAll,
        side: dimmed
            ? const BorderSide(color: TechColors.border, width: 1.2)
            : filled ? BorderSide.none : const BorderSide(color: TechColors.brand, width: 1.2),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: TechSize.minTouch,
          width: double.infinity,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(dimmed ? Icons.lock_outline_rounded : icon, size: 16, color: fg),
            const SizedBox(width: 4),
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: fg)),
            ),
          ]),
        ),
      ),
    );
  }
}
