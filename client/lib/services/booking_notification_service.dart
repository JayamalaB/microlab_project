import 'dart:async';
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/app_constants.dart';
import 'socket_service.dart';

// A notification button pressed WITHOUT opening the app (Android Decline —
// showsUserInterface: false). Runs in a background isolate: no socket, no app
// state — so the decline goes to the server over REST with the saved login
// token. If it fails (no network), the offer just times out after 40 s and
// moves to the next technician, as before.
@pragma('vm:entry-point')
Future<void> onBackgroundNotificationAction(NotificationResponse response) async {
  if (response.actionId != 'decline_booking') return;
  try {
    DartPluginRegistrant.ensureInitialized();
    int bookingId = response.id ?? 0;
    if (response.payload?.isNotEmpty == true) {
      final data = jsonDecode(response.payload!) as Map<String, dynamic>;
      bookingId = int.tryParse('${data['bookingId']}') ?? bookingId;
    }
    if (bookingId <= 0) return;

    final prefs = await SharedPreferences.getInstance();
    // Don't show this request again when the app is next opened.
    final pending = prefs.getString('pending_fcm_booking');
    if (pending != null && pending.isNotEmpty) {
      final p = jsonDecode(pending) as Map<String, dynamic>;
      if (int.tryParse('${p['bookingId']}') == bookingId) {
        await prefs.remove('pending_fcm_booking');
      }
    }

    final token = prefs.getString('auth_token');
    if (token == null || token.isEmpty) return;
    await http
        .post(
          Uri.parse('${AppConstants.serverUrl}/api/technicians/bookings/$bookingId/decline'),
          headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
        )
        .timeout(const Duration(seconds: 15));
  } catch (_) {
    // Nothing else to do here — the offer times out and moves on.
  }
}

// ─── BookingNotificationService ───────────────────────────────────────────────

class BookingNotificationService {
  BookingNotificationService._();
  static final BookingNotificationService instance = BookingNotificationService._();

  static const _channelId     = 'booking_requests';
  static const _channelName   = 'Booking Requests';
  static const _actionAccept  = 'accept_booking';
  static const _actionDecline = 'decline_booking';

  // How close together two deliveries must be to count as a duplicate.
  // Socket.IO + FCM both fire for the same booking within ~1 second.
  // Server retries fire 43 seconds later — well outside this window.
  static const _dedupSeconds = 5;

  final _plugin = FlutterLocalNotificationsPlugin();

  // ── Overlay tracking ───────────────────────────────────────────────────────
  // bookingIds currently being displayed in the in-app overlay.
  // Prevents FCM from showing a notification while the overlay is already open.
  // Separate from notification dedup — overlay and notification are two
  // different UI paths and need independent guards.
  final _overlayIds = <int>{};

  // ── Notification dedup ─────────────────────────────────────────────────────
  // Timestamp of the last time we showed a notification for each bookingId.
  // Replaces the old permanent _activeIds Set — the key difference:
  //   OLD: once shown, NEVER shown again for the same bookingId
  //         → server retries (attempt 2, 3) were silently blocked ✗
  //   NEW: shown again if more than _dedupSeconds have passed
  //         → socket+FCM double delivery (~1s apart) blocked ✓
  //         → server retry (43s later) allowed through ✓
  final _lastShownAt = <int, DateTime>{};

  // ── Pending state ──────────────────────────────────────────────────────────
  SocketBooking? _pendingAccept;
  SocketBooking? _pendingBackgroundBooking;

  // ── booking_cancelled subscription ────────────────────────────────────────
  StreamSubscription<int>? _cancelSub;

  // ── Accept stream ──────────────────────────────────────────────────────────
  final _acceptedCtrl = StreamController<SocketBooking>.broadcast();
  Stream<SocketBooking> get onAccepted => _acceptedCtrl.stream;

  // ── Preferred assignment stream ────────────────────────────────────────────
  // Fires the number to show ("#…") when the server assigns a booking directly
  // (no Accept needed). [refLabel] is the push's "Ref No. 183114" /
  // "Admin No. 10000325"; the internal bookingId is only the last resort.
  final _preferredAssignmentCtrl = StreamController<String>.broadcast();
  Stream<String> get onPreferredAssignment => _preferredAssignmentCtrl.stream;

  void firePreferredAssignment(int bookingId, [String refLabel = '']) {
    _log('Preferred assignment received — #$bookingId');
    final no = refLabel.trim().replaceFirst(RegExp(r'^(Ref|Admin|Booking) No\.\s*'), '').trim();
    if (_preferredAssignmentCtrl.hasListener) {
      _preferredAssignmentCtrl.add(no.isNotEmpty ? no : bookingId.toString());
    }
  }

  // ── Init ───────────────────────────────────────────────────────────────────
  // Called once from main() after NotificationService.initialize().
  // Subscribes to booking_cancelled so stale pending state is cleared
  // when the server exhausts all 3 attempts and moves to the next technician.
  void init() {
    _cancelSub?.cancel();
    _cancelSub = SocketService.instance.onBookingCancelled.listen(_onServerCancelled);
    _log('init() — listening to booking_cancelled');
    _initIosPushActions();
  }

  // ── iOS booking_request push: Accept / Decline / tap ───────────────────────
  // On iOS the booking request alert is shown by Apple (APNs), not by this
  // app, so its button presses and taps don't reach
  // onDidReceiveNotificationResponse. AppDelegate.swift catches them and keeps
  // the latest one until we take it here; it also calls
  // bookingActionAvailable when the app is already running. Each one is then
  // handled exactly like the Android notification via handleNotificationAction.
  static const _iosActionChannel = MethodChannel('microlab/booking_action');

  final _iosTapCtrl = StreamController<int>.broadcast();
  /// iOS: the technician tapped a booking request alert — the booking is now
  /// the pending background booking, ready for the request overlay.
  Stream<int> get onIosBookingTapped => _iosTapCtrl.stream;

  void _initIosPushActions() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    _iosActionChannel.setMethodCallHandler((call) async {
      if (call.method == 'bookingActionAvailable') await _takeIosPushAction();
    });
    // Cold start: the tap/button that launched the app is already waiting.
    _takeIosPushAction();
  }

  Future<void> _takeIosPushAction() async {
    try {
      final raw = await _iosActionChannel.invokeMethod<Map<dynamic, dynamic>>('takePendingAction');
      if (raw == null) return;
      final action = raw['action'] as String?;
      final data   = Map<String, dynamic>.from(raw['data'] as Map? ?? const {});
      if (data['type'] != 'booking_request') return;
      final bookingId = int.tryParse('${data['bookingId']}') ?? 0;
      if (bookingId == 0) return;
      _log('iOS push $action — #$bookingId');

      final isTap = action == 'tap';
      handleNotificationAction(NotificationResponse(
        notificationResponseType: isTap
            ? NotificationResponseType.selectedNotification
            : NotificationResponseType.selectedNotificationAction,
        id:       bookingId,
        actionId: isTap ? null : action, // accept_booking / decline_booking
        payload:  jsonEncode(data),
      ));
      if (isTap) _iosTapCtrl.add(bookingId);
    } catch (e) {
      _log('iOS push action error: $e');
    }
  }

  // Server sent booking_cancelled for this bookingId — all 3 attempts exhausted
  // and the booking has been reassigned to the next technician.
  // Clear everything so the tech cannot accept a booking that is no longer theirs.
  void _onServerCancelled(int bookingId) {
    _log('booking_cancelled received — #$bookingId — clearing pending state');

    if (_pendingBackgroundBooking?.bookingId == bookingId) {
      _pendingBackgroundBooking = null;
    }
    _lastShownAt.remove(bookingId);
    _plugin.cancel(bookingId); // remove from notification drawer if still showing
  }

  // ── Overlay guards ─────────────────────────────────────────────────────────

  void markOverlayHandling(int bookingId) => _overlayIds.add(bookingId);

  void clearOverlayHandling(int bookingId) => _overlayIds.remove(bookingId);

  // ── Pending accept ─────────────────────────────────────────────────────────

  SocketBooking? consumePendingAccept() {
    final b = _pendingAccept;
    _pendingAccept = null;
    return b;
  }

  // ── Pending background booking ─────────────────────────────────────────────

  void setPendingBackgroundBooking(SocketBooking booking) {
    _pendingBackgroundBooking = booking;
  }

  SocketBooking? consumePendingBackgroundBooking() {
    final b = _pendingBackgroundBooking;
    _pendingBackgroundBooking = null;
    return b;
  }

  // Reads any booking saved by the FCM background isolate via SharedPreferences
  // and promotes it to _pendingBackgroundBooking so the main isolate can show it.
  // Call this on app resume / cold start before calling consumePendingBackgroundBooking.
  Future<void> checkAndSetFcmPendingBooking() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('pending_fcm_booking');
      if (raw == null || raw.isEmpty) return;
      await prefs.remove('pending_fcm_booking');
      final booking = SocketBooking.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      _pendingBackgroundBooking ??= booking;
      _log('FCM prefs booking promoted — #${booking.bookingId}');
    } catch (e) {
      _log('checkAndSetFcmPendingBooking error: $e');
    }
  }

  // ── Show notification ──────────────────────────────────────────────────────

  Future<void> showBookingNotification(SocketBooking booking) async {
    // 0. Already accepted by this technician — a repeated request (socket or
    //    push) for it never shows or beeps again.
    if (SocketService.instance.acceptedBookingIds.contains(booking.bookingId)) {
      _log('Ignored — booking #${booking.bookingId} already accepted');
      return;
    }

    // 1. Block if the overlay is already showing this booking.
    if (_overlayIds.contains(booking.bookingId)) return;

    // 2. Short-term dedup: block if shown within the last _dedupSeconds.
    //    This stops socket + FCM delivering the same event twice within ~1s.
    //    Server retries arrive 43s later → NOT blocked → notification re-shows. ✓
    final last = _lastShownAt[booking.bookingId];
    if (last != null &&
        DateTime.now().difference(last).inSeconds < _dedupSeconds) {
      _log('Deduped (${DateTime.now().difference(last).inSeconds}s ago) — booking #${booking.bookingId}');
      return;
    }
    _lastShownAt[booking.bookingId] = DateTime.now();

    final name    = booking.patientName.isEmpty ? 'Patient' : booking.patientName;
    final address = booking.patientAddress.isEmpty ? 'Location pending' : booking.patientAddress;

    final payload = jsonEncode({
      'bookingId':      booking.bookingId,
      'patientId':      booking.patientId,
      'patientName':    booking.patientName,
      'patientMobile':  booking.patientMobile,
      'patientAddress': booking.patientAddress,
      'patientLat':     booking.patientLat,
      'patientLng':     booking.patientLng,
      'hospital':       booking.hospital,
      'bookingType':    booking.bookingType,
      'branchId':       booking.branchId,
      'branchName':     booking.branchName,
      'notes':          booking.notes,
      'slotLabel':       booking.slotLabel,
      'appointmentTime': booking.appointmentTime,
      'referenceNo':    booking.referenceNo,
      'bookingRef':     booking.bookingRef,
      'createdAt':      booking.createdAt.toIso8601String(),
    });

    // Ref No. (lab) or Admin No. — never our internal booking id.
    final ref     = booking.refLabel;
    final heading = ref == null ? name : '$name · $ref';

    await _plugin.show(
      booking.bookingId,
      'New Booking Request',
      heading,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          enableVibration: true,
          timeoutAfter: AppConstants.bookingRequestTimeoutSeconds * 1000,
          styleInformation: BigTextStyleInformation(
            '$heading\n'
            '📍 $address\n'
            '🕐 ${appointmentLabel(booking)}'
            '${booking.notes != null ? '\n📝 Note: ${booking.notes}' : ''}',
          ),
          actions: const [
            AndroidNotificationAction(
              _actionAccept,
              'Accept',
              showsUserInterface: true,
              cancelNotification: true,
            ),
            AndroidNotificationAction(
              _actionDecline,
              'Decline',
              // Doesn't bring the app up. While the app is running the press
              // still reaches handleNotificationAction (socket decline);
              // otherwise onBackgroundNotificationAction (REST decline).
              showsUserInterface: false,
              cancelNotification: true,
            ),
          ],
        ),
      ),
      payload: payload,
    );
    _log('Shown — booking #${booking.bookingId}');
  }

  void cancelBookingNotification(int bookingId) {
    _lastShownAt.remove(bookingId);
    _plugin.cancel(bookingId);
  }

  // ── Handle notification action ─────────────────────────────────────────────

  void handleNotificationAction(NotificationResponse response) {
    final bookingId = response.id ?? 0;
    _log('Action — id=$bookingId  action=${response.actionId}');

    SocketBooking? booking;
    try {
      if (response.payload?.isNotEmpty == true) {
        booking = SocketBooking.fromJson(
          jsonDecode(response.payload!) as Map<String, dynamic>,
        );
      }
    } catch (e) {
      _log('Payload parse error: $e');
      return;
    }
    if (booking == null) return;

    if (response.actionId == _actionAccept) {
      // ── Accept button ─────────────────────────────────────────────────────
      if (_pendingBackgroundBooking?.bookingId == bookingId) {
        _pendingBackgroundBooking = null;
      }
      _lastShownAt.remove(bookingId);
      void doEmit() {
        SocketService.instance.emitBookingAccepted(
          bookingId:      booking!.bookingId,
          technicianId:   SocketService.instance.userId,
          technicianName: SocketService.instance.userName,
          sessionId:      SocketService.instance.sessionId,
        );
      }
      if (SocketService.instance.isConnected) {
        doEmit();
      } else {
        // Socket is down (common when app is backgrounded) — queue the emit
        // for when the socket reconnects so the server receives the accept.
        SocketService.instance.onConnected
            .where((connected) => connected)
            .take(1)
            .listen((_) => doEmit());
      }
      if (_acceptedCtrl.hasListener) {
        _acceptedCtrl.add(booking);
      } else {
        _pendingAccept = booking;
      }
    } else if (response.actionId == _actionDecline) {
      // ── Decline button ────────────────────────────────────────────────────
      if (_pendingBackgroundBooking?.bookingId == bookingId) {
        _pendingBackgroundBooking = null;
      }
      _lastShownAt.remove(bookingId);
      void doEmit() {
        SocketService.instance.emitBookingRejected(
          bookingId:    booking!.bookingId,
          technicianId: SocketService.instance.userId,
        );
      }
      if (SocketService.instance.isConnected) {
        doEmit();
      } else {
        // Socket is down (common when app is backgrounded) — queue the emit
        // for when the socket reconnects so the server actually receives the
        // decline. Without this, a decline tapped while disconnected is lost
        // silently: the server just times out and retries this same
        // technician instead of moving to the next one.
        SocketService.instance.onConnected
            .where((connected) => connected)
            .take(1)
            .listen((_) => doEmit());
      }
    } else {
      // ── Body tap — open app, show overlay, do not accept/decline ──────────
      _pendingBackgroundBooking ??= booking;
    }
  }

  static void _log(String msg) {
    if (kDebugMode) {
      debugPrint('${DateTime.now().toIso8601String().substring(11, 23)} [BNS] $msg');
    }
  }
}

// ─── Shared time formatter ────────────────────────────────────────────────────

/// The appointment time for the booking-request notification: "Slot: 11:00 AM"
/// from the exact time ("11:00"), else the slot label, else — older servers
/// that send neither — when the booking was made.
String appointmentLabel(SocketBooking b) {
  final t = (b.appointmentTime ?? '').trim();
  final parts = t.split(':');
  if (parts.length >= 2) {
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h != null && m != null) {
      final h12 = h % 12 == 0 ? 12 : h % 12;
      return 'Slot: $h12:${m.toString().padLeft(2, '0')} ${h < 12 ? 'AM' : 'PM'}';
    }
  }
  final label = (b.slotLabel ?? '').trim();
  if (label.isNotEmpty) return 'Slot: $label';
  return formatBookingTime(b.createdAt);
}

String formatBookingTime(DateTime dt) {
  final hour = dt.hour > 12 ? dt.hour - 12 : (dt.hour == 0 ? 12 : dt.hour);
  final min  = dt.minute.toString().padLeft(2, '0');
  final ampm = dt.hour >= 12 ? 'PM' : 'AM';
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${dt.day} ${months[dt.month - 1]}, $hour:$min $ampm';
}
