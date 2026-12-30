import 'dart:async';
import 'dart:convert';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/services/package_pager.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';
import 'package:microlab/services/customer_refresh_notifier.dart';
import 'package:microlab/services/razorpay_service.dart';
import 'package:microlab/services/socket_service.dart';
import 'package:microlab/utils/phlebo_logger.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'booking_widgets.dart';
import 'package:microlab/models.dart';
import 'tracking_map_screen.dart';
import 'order_details_screen.dart';
import 'customer_dashboard_screen.dart' show TestDetailSheet;

class MyBookingsScreen extends StatefulWidget {
  final BookingModel? initialBooking;
  final bool embedded;
  final ValueNotifier<int>? refreshTrigger;
  // When embedded in a tab stack: whether this tab is the one on screen.
  final bool Function()? isActive;
  const MyBookingsScreen({super.key, this.initialBooking, this.embedded = false, this.refreshTrigger, this.isActive});

  @override
  State<MyBookingsScreen> createState() => _MyBookingsScreenState();
}

class _MyBookingsScreenState extends State<MyBookingsScreen> with WidgetsBindingObserver {
  List<BookingModel> _bookings = [];
  bool _isLoading = true;
  String? _error;
  String _bookingsFilter = 'All';
  String _dateFilter = 'All Time'; // 'All Time' | 'This Month' | 'Last Month' | 'This Year'
  String? _selectedPatientId; // null = All Patients

  static const _upcomingStatuses = {
    'Pending', 'Upcoming', 'Confirmed', 'Phlebotomist Allocated', 'Phlebotomist On the Way',
    'Phlebotomist Arrived', 'Collection In Progress', 'In Progress',
  };
  static const _completedStatuses = {
    'Completed', 'Sample Collected', 'Handed to Lab', 'Handed to Lab Pending',
  };
  static const _cancelledStatuses = {'Cancelled'};

  StreamSubscription<BookingAcceptedEvent>? _acceptedSub;
  StreamSubscription<int>? _enRouteSub;
  StreamSubscription<int>? _arrivedSub;
  StreamSubscription<int>? _collectedSub;
  StreamSubscription<bool>? _connectedSub;
  StreamSubscription<int>? _handedSub;

  @override
  void initState() {
    super.initState();
    _loadBookings();
    widget.refreshTrigger?.addListener(_loadBookings);
    WidgetsBinding.instance.addObserver(this);
    CustomerRefreshNotifier.instance.addListener(_onFcmRefresh);
    _acceptedSub  = SocketService.instance.onBookingAccepted.listen((_) => _loadBookings());
    _enRouteSub   = SocketService.instance.onTechnicianEnRoute.listen((_) => _loadBookings());
    _arrivedSub   = SocketService.instance.onTechnicianArrived.listen((_) => _loadBookings());
    _collectedSub = SocketService.instance.onCollectionCompleted.listen((_) => _loadBookings());
    _connectedSub = SocketService.instance.onConnected.listen((_) => _loadBookings());
    _handedSub    = SocketService.instance.onHandedToLab.listen((_) => _loadBookings());
  }

  // Reloads keep the list on screen (utils/refresh_helper.dart): the
  // full-screen spinner and error are for the first load only.
  bool _loadedOnce = false;
  final _refresh = KeepDataRefresh();
  final _resume  = ResumeReloadGate();

  // Pulls, live events and pushes can arrive together: one request at a time,
  // then one more if anything asked meanwhile.
  late final _reloads = RefreshQueue(_reloadBookings);
  Future<void> _loadBookings() => _reloads.request();

  Future<void> _reloadBookings() async {
    if (!mounted) return;
    if (KeepDataRefresh.fullLoading(hasData: _loadedOnce)) {
      setState(() { _isLoading = true; _error = null; });
    }
    await _refresh.run(
      context: context,
      hasData: _loadedOnce,
      load: _fetchBookings,
      onEmptyError: (_) {
        if (mounted) setState(() { _error = 'Could not load bookings'; _isLoading = false; });
      },
    );
  }

  Future<void> _fetchBookings() async {
    final raw = await ApiService.getMyBookingsOrThrow();
    debugPrint('[MyBookings] raw rows: ${raw.length}');
    final mapped = <BookingModel>[];
    for (final row in raw) {
      try {
        mapped.add(_fromApi(row));
      } catch (e) {
        debugPrint('[MyBookings] _fromApi failed for row: $row\nError: $e');
      }
    }
    if (widget.initialBooking != null &&
        !mapped.any((b) => b.id == widget.initialBooking!.id)) {
      mapped.insert(0, widget.initialBooking!);
    }
    debugPrint('[MyBookings] mapped ${mapped.length} booking(s)');
    if (!mounted) return;
    setState(() { _bookings = mapped; _isLoading = false; _error = null; _loadedOnce = true; });
    _maybePromptFeedback();
  }

  static String _mapStatus(String raw) {
    switch (raw) {
      case 'pending':    return 'Pending';
      case 'scheduled':  return 'Upcoming';
      case 'confirmed':  return 'Confirmed';
      case 'assigned':   return 'Phlebotomist Allocated';
      case 'technician_assigned': return 'Phlebotomist Allocated'; // admin panel value
      // ip_bookings.status follows each technician step.
      case 'en_route':             return 'Phlebotomist On the Way';
      case 'arrived':              return 'Phlebotomist Arrived';
      case 'collection_started':   return 'Collection In Progress';
      case 'sample_collected':     return 'Sample Collected';
      case 'collected':            return 'Sample Collected'; // older value
      case 'otp_verified':         return 'Sample Collected';
      case 'submitted':            return 'Handed to Lab';
      case 'handed_to_lab_pending': return 'Handed to Lab';
      case 'handed_to_lab':        return 'Handed to Lab';
      case 'completed':            return 'Completed';
      case 'cancelled':  return 'Cancelled';
      // Unknown value: "some_value" -> "Some Value".
      default:
        final words = raw.split('_').where((w) => w.isNotEmpty);
        return words.isEmpty
            ? 'Unknown'
            : words.map((w) => w[0].toUpperCase() + w.substring(1)).join(' ');
    }
  }

  static List<String> _parsePresImages(dynamic raw) {
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw as String) as List;
      return list.map((e) => e.toString()).toList();
    } catch (_) { return []; }
  }

  static BookingModel _fromApi(Map<String, dynamic> b) {
    // test_items format: "productId:::Name:::price:::type|||..."
    final rawItems = (b['test_items'] as String? ?? '')
        .split('|||')
        .where((s) => s.isNotEmpty)
        .toList();
    final tests = rawItems.map((raw) {
      final parts = raw.split(':::');
      final productId = parts.isNotEmpty ? parts[0] : '0';
      final name      = parts.length > 1 ? parts[1] : 'Unknown';
      final price     = parts.length > 2 ? (double.tryParse(parts[2]) ?? 0.0) : 0.0;
      final type      = parts.length > 3 ? parts[3] : 'test';
      final preInstr  = parts.length > 4 && parts[4].isNotEmpty ? parts[4] : null;
      return TestModel(
        id: productId,
        name: name,
        type: type == 'package' ? 'package' : 'single',
        category: '',
        description: '',
        hasOffer: false,
        originalPrice: price,
        finalPrice: price,
        docRequired: false,
        reportStatus: '',
        preInstructions: preInstr,
      );
    }).toList();

    final total      = double.tryParse(b['total_amount']?.toString() ?? '') ?? 0.0;
    final itemsTotal = double.tryParse(b['items_total']?.toString() ?? '') ?? total;
    final amountPaid = double.tryParse(b['amount_paid']?.toString() ?? '') ?? 0.0;
    final amountDue  = double.tryParse(b['amount_due']?.toString() ?? '') ?? (total - amountPaid).clamp(0, double.infinity);
    // Technician's on-site additional charge — inside total, so it is backed
    // out of the service charge below and shown as its own line.
    final additionalCharge = double.tryParse(b['additional_charge_amount']?.toString() ?? '') ?? 0.0;
    // Technician's on-site discount — already taken off total, so it is added
    // back for the service charge and shown as its own line.
    final discount = double.tryParse(b['technician_discount_amount']?.toString() ?? '') ?? 0.0;

    final presImages = _parsePresImages(b['presc_image_url']);
    final presStatus = b['prescription_status'] as String?;

    final bookingType = b['booking_type'] as String? ?? 'lab_visit';
    final mode = bookingType == 'home_collection' ? 'Home Collection' : 'Lab Appointment';

    DateTime date;
    final collDate = b['collection_date'] as String?;
    if (collDate != null && collDate.isNotEmpty) {
      date = DateTime.tryParse(collDate) ?? DateTime.now();
    } else {
      date = DateTime.tryParse(b['created_at'] as String? ?? '') ?? DateTime.now();
    }

    BranchModel? branch;
    if (b['branch_id'] != null && b['branch_name'] != null) {
      branch = BranchModel(
        id: b['branch_id'].toString(),
        name: b['branch_name'] as String,
        address: b['branch_address'] as String? ?? '',
        location: b['branch_location'] as String?,
        pincode: b['branch_pincode']?.toString(),
      );
    }

    final member = MemberModel(
      id: b['patient_id']?.toString() ?? '0',
      name: (b['patient_name'] as String? ?? 'Patient').toUpperCase(),
      mobile: b['patient_mobile'] as String? ?? '',
      gender: '',
      location: '',
      address: '',
    );

    final slotLabel = (b['slot_label'] as String?) ??
                      (b['slot_time_formatted'] as String?);

    return BookingModel(
      id:                  b['booking_ref'] as String? ?? b['booking_id_num'].toString(),
      bookingIdNum:        b['booking_id_num'] != null ? (b['booking_id_num'] as num).toInt() : null,
      member:              member,
      tests:               tests,
      mode:                mode,
      address:             b['collection_address'] as String?,
      pincode:             b['collection_pincode']?.toString(),
      city:                b['collection_city']    as String?,
      branch:              branch,
      date:                date,
      timeSlot:            slotLabel ?? 'Not specified',
      paymentType:         amountPaid >= total && total > 0 ? 'full' : 'pay_later',
      serviceCharge:       (total + discount - itemsTotal - additionalCharge).clamp(0, double.infinity),
      additionalCharge:    additionalCharge,
      additionalChargeReason: b['additional_charge_reason'] as String?,
      discount:            discount,
      discountReason:      b['technician_discount_reason'] as String?,
      testsTotal:          itemsTotal,
      grandTotal:          total,
      paidAmount:          amountPaid,
      amountDue:           amountDue,
      paymentStatus:       b['payment_status'] as String?,
      paymentMode:         b['payment_mode']   as String?,
      status:              _mapStatus(b['booking_status'] as String? ?? 'pending'),
      createdAt:           DateTime.tryParse(b['created_at'] as String? ?? '') ?? DateTime.now(),
      docRequired:         presImages.isNotEmpty,
      docVerified:         presStatus == 'verified',
      prescriptionStatus:  presStatus,
      prescriptionImages:  presImages,
      collectionStatus:    b['collection_status'] as String?,
      visitGroupId:        b['visit_group_id']    as String?,
      technicianName:      b['tech_name']         as String?,
      technicianMobile:    b['tech_mobile']        as String?,
      technicianPhoto:     b['tech_photo']         as String?,
      technicianId:        b['technician_id'] != null ? (b['technician_id'] as num).toInt() : null,
      patientLat:          b['collection_latitude']  != null ? double.tryParse(b['collection_latitude'].toString())  : null,
      patientLng:          b['collection_longitude'] != null ? double.tryParse(b['collection_longitude'].toString()) : null,
      rating:              b['overall_rating'] != null ? (b['overall_rating'] as num).toInt() : null,
      feedbackComment:     b['feedback_comments'] as String?,
      reportUrl:           b['report_url'] as String?,
      refundAmount:        b['refund_amount'] != null ? double.tryParse(b['refund_amount'].toString()) : null,
      actualRefundAmount:  b['actual_refund_amount'] != null ? double.tryParse(b['actual_refund_amount'].toString()) : null,
      refundStatus:        b['refund_status'] as String?,
      rescheduleCount:     b['reschedule_count'] != null ? (b['reschedule_count'] as num).toInt() : 0,
      canReschedule:       b['can_reschedule'] as bool? ?? true,
      bookingRef:          b['booking_ref']  as String?,
      referenceNo:         b['reference_no'] as String?,
      collectionNotes:          b['collection_notes'] as String?,
      doctorName:               b['doctor_name'] as String?,
      serviceChargeProductName: b['service_charge_product_name'] as String?,
      serviceChargeStatus:      b['service_charge_status'] as String?,
      serviceChargeKm:          double.tryParse(b['service_charge_km']?.toString() ?? ''),
      hasReport:                ((b['asmx_report_count'] as num?) ?? 0) > 0,
    );
  }

  List<({MemberModel member, List<BookingModel> bookings})> get _patientGroups {
    final map = <String, List<BookingModel>>{};
    final members = <String, MemberModel>{};
    for (final b in _bookings) {
      final id = b.member.id;
      map.putIfAbsent(id, () => []).add(b);
      members.putIfAbsent(id, () => b.member);
    }
    final groups = map.entries
        .map((e) => (member: members[e.key]!, bookings: e.value))
        .toList()
      ..sort((a, b) => b.bookings.first.createdAt.compareTo(a.bookings.first.createdAt));
    return groups;
  }

  bool _matchesDateFilter(BookingModel b) {
    if (_dateFilter == 'All Time') return true;
    final now = DateTime.now();
    final d = b.date;
    if (_dateFilter == 'This Month') return d.year == now.year && d.month == now.month;
    if (_dateFilter == 'Last Month') {
      final lm = DateTime(now.year, now.month - 1);
      return d.year == lm.year && d.month == lm.month;
    }
    if (_dateFilter == 'This Year') return d.year == now.year;
    return true;
  }


  List<BookingModel> _visibleFlatBookings() {
    var list = _selectedPatientId != null
        ? _bookings.where((b) => b.member.id == _selectedPatientId).toList()
        : List<BookingModel>.from(_bookings);
    if (_bookingsFilter == 'Upcoming') {
      list = list.where((b) => _upcomingStatuses.contains(b.status)).toList();
    } else if (_bookingsFilter == 'Completed') {
      list = list.where((b) => _completedStatuses.contains(b.status)).toList();
    } else if (_bookingsFilter == 'Cancelled') {
      list = list.where((b) => _cancelledStatuses.contains(b.status)).toList();
    }
    list = list.where(_matchesDateFilter).toList();
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  void _showDetail(BookingModel booking) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _BookingDetailSheet(
        booking: booking,
        onPaymentSuccess: _loadBookings,
      ),
    );
  }

  @override
  void dispose() {
    widget.refreshTrigger?.removeListener(_loadBookings);
    WidgetsBinding.instance.removeObserver(this);
    CustomerRefreshNotifier.instance.removeListener(_onFcmRefresh);
    _acceptedSub?.cancel();
    _enRouteSub?.cancel();
    _arrivedSub?.cancel();
    _collectedSub?.cancel();
    _connectedSub?.cancel();
    _handedSub?.cancel();
    super.dispose();
  }

  // Bookings already offered the automatic rating popup, so it opens once per
  // booking; the card's "Rate your experience" button stays for later.
  static const _feedbackPromptedKey = 'feedback_prompted_booking_ids';
  bool _feedbackPromptOpen = false;

  Future<void> _maybePromptFeedback() async {
    if (_feedbackPromptOpen || !mounted) return;
    final cutoff = DateTime.now().subtract(const Duration(days: 7));
    final candidates = _bookings.where((b) =>
        (b.status == 'Handed to Lab' || b.status == 'Completed') &&
        b.rating == null &&
        b.bookingIdNum != null &&
        b.date.isAfter(cutoff)).toList();
    if (candidates.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final prompted = prefs.getStringList(_feedbackPromptedKey) ?? <String>[];
    BookingModel? pick;
    for (final b in candidates) {
      if (!prompted.contains('${b.bookingIdNum}')) { pick = b; break; }
    }
    if (pick == null || !mounted || _feedbackPromptOpen) return;
    // Only over this screen itself: not on a hidden tab or under another sheet.
    if (!(widget.isActive?.call() ?? true)) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    prompted.add('${pick.bookingIdNum}');
    await prefs.setStringList(_feedbackPromptedKey,
        prompted.length > 50 ? prompted.sublist(prompted.length - 50) : prompted);
    _feedbackPromptOpen = true;
    try {
      if (!mounted) return;
      await _showFeedback(context, pick, onRefresh: _loadBookings, autoPrompt: true);
    } finally {
      _feedbackPromptOpen = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_resume.shouldReload(state)) _loadBookings();
  }

  void _onFcmRefresh() {
    if (CustomerRefreshNotifier.instance.lastEvent ==
        CustomerRefreshEvent.bookingStatusChanged) {
      _loadBookings();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) {
      return CustomerThemeScope(
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: double.infinity,
            color: AppColors.brandGreen,
            height: MediaQuery.of(context).padding.top + 56,
            padding: EdgeInsets.only(top: MediaQuery.of(context).padding.top),
            child: const Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: CxSpace.gutter),
                child: Text(
                  'My Bookings',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2),
                ),
              ),
            ),
          ),
          Expanded(child: _buildBody()),
        ],
        ),
      );
    }

    return CustomerThemeScope(
      child: Scaffold(
      backgroundColor: CxColors.page,
      appBar: AppBar(
        backgroundColor: AppColors.brandGreen,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 20),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('My Bookings',
            style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
      ),
      body: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      // The filters and the list start where they will be once loaded.
      return ColoredBox(
        color: CxColors.page,
        child: Column(children: [
          _buildFilters(),
          const Padding(
            padding: EdgeInsets.fromLTRB(CxSpace.gutter, CxSpace.md, CxSpace.gutter, 4),
            child: CxShimmer(child: CxSkeletonLine(width: 80, style: TextStyle(fontSize: 13))),
          ),
          Expanded(
            child: CxSkeletonCardList(
              label: 'Loading your bookings',
              padding: const EdgeInsets.symmetric(horizontal: CxSpace.gutter),
              gap: 10,
              itemBuilder: (_, __) => const CxBookingCardSkeleton(),
            ),
          ),
        ]),
      );
    }
    if (_error != null) {
      return ColoredBox(
        color: CxColors.page,
        child: PullToRefresh(
          onRefresh: _loadBookings,
          color: AppColors.brandGreen,
          child: CxErrorState(
            title: 'Couldn\'t load bookings',
            message: _error!,
            retryLabel: 'Retry',
            onRetry: _loadBookings,
          ),
        ),
      );
    }

    final flatItems = _visibleFlatBookings();

    return RefreshIndicator(
          onRefresh: () async => _loadBookings(),
          color: AppColors.brandGreen,
          child: ColoredBox(
            color: CxColors.page,
            child: CustomScrollView(
              slivers: [
                // Pinned, not above the scroll view, so that a pull that
                // starts on the filters refreshes too.
                PinnedHeaderSliver(child: _buildFilters()),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(CxSpace.gutter, CxSpace.md, CxSpace.gutter, 4),
                    child: Text(
                      '${flatItems.length} booking${flatItems.length == 1 ? '' : 's'}',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: CxColors.textSecondary),
                    ),
                  ),
                ),
                if (_bookings.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: const CxEmptyState(
                      icon: Icons.calendar_today_outlined,
                      title: 'No bookings yet',
                      message: 'Your booked tests will appear here.',
                    ),
                  )
                else if (flatItems.isEmpty)
                  SliverFillRemaining(hasScrollBody: false, child: _buildFilterEmptyState())
                else
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(CxSpace.gutter, 0, CxSpace.gutter, 32),
                    sliver: SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (_, i) {
                          final b = flatItems[i];
                          return _BookingCard(
                            booking: b,
                            chargeApplies: false,
                            onTap: () => _showDetail(b),
                            onFeedbackSubmitted: _loadBookings,
                            onCancelled: _loadBookings,
                          );
                        },
                        childCount: flatItems.length,
                      ),
                    ),
                  ),
              ],
            ),
          ),
    );
  }

  Widget _buildFilters() {
    const statusTabs = ['All', 'Upcoming', 'Completed', 'Cancelled'];
    const statusTabKeys = ['All', 'Upcoming', 'Completed', 'Cancelled'];
    final patients = _patientGroups.map((g) => g.member).toList();
    return Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (patients.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(CxSpace.gutter, 10, CxSpace.gutter, 6),
              child: Container(
                height: 42,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: CxColors.page,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: CxColors.border),
                ),
                child: DropdownButton<String?>(
                  value: _selectedPatientId,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: CxColors.textSecondary),
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: CxColors.textPrimary),
                  hint: const Text('👥 All Patients',
                      style: TextStyle(fontSize: 13, color: CxColors.textSecondary)),
                  onChanged: (v) => setState(() => _selectedPatientId = v),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('👥 All Patients',
                          style: TextStyle(fontSize: 13, color: CxColors.textSecondary)),
                    ),
                    ...patients.map((m) => DropdownMenuItem<String?>(
                      value: m.id,
                      child: Row(children: [
                        Container(
                          width: 22, height: 22,
                          decoration: const BoxDecoration(
                            color: AppColors.brandGreenSurface,
                            shape: BoxShape.circle,
                          ),
                          child: Center(child: Text(
                            m.name.isNotEmpty ? m.name[0] : '?',
                            style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: AppColors.brandGreen),
                          )),
                        ),
                        const SizedBox(width: 8),
                        Text(m.name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: CxColors.textPrimary)),
                      ]),
                    )),
                  ],
                ),
              ),
            ),
          // Status: 4 equal tabs in one track — always fits the width, so
          // "Cancelled" is never cut off. Always 12 px below the header (the
          // patient picker, when shown, already sits above it).
          Padding(
            padding: EdgeInsets.fromLTRB(
                CxSpace.gutter, patients.length > 1 ? 4 : 12, CxSpace.gutter, 0),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: CxColors.page,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: CxColors.border),
              ),
              child: Row(
                children: List.generate(statusTabs.length, (idx) {
                  final key = statusTabKeys[idx];
                  final sel = _bookingsFilter == key;
                  return Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _bookingsFilter = key),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        height: 36,
                        alignment: Alignment.center,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          color: sel ? CxColors.brand : Colors.transparent,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(statusTabs[idx],
                              maxLines: 1,
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                                  color: sel ? Colors.white : CxColors.textSecondary)),
                        ),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(CxSpace.gutter, 0, CxSpace.gutter, CxSpace.md),
            child: Row(
              children: ['All Time', 'This Month', 'Last Month', 'This Year'].map((t) {
                final sel = _dateFilter == t;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () => setState(() => _dateFilter = t),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: sel ? const Color(0xFFE8F5E9) : Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: sel ? CxColors.brand : CxColors.border),
                      ),
                      child: Text(t,
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500,
                              color: sel ? CxColors.brand : CxColors.textSecondary)),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          const Divider(height: 1),
        ],
      ),
    );
  }

  Widget _buildFilterEmptyState() {
    return CxEmptyState(
      icon: Icons.filter_list_off_rounded,
      title: 'No $_bookingsFilter bookings',
      message: 'Try a different filter to see more bookings.',
    );
  }
}

Future<void> _showFeedback(BuildContext context, BookingModel booking,
    {VoidCallback? onRefresh, bool autoPrompt = false}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _FeedbackSheet(
      booking: booking,
      autoPrompt: autoPrompt,
      onSubmit: (rating, comment) async {
        final result = await ApiService.submitFeedback(
          booking.bookingIdNum!, rating, comment);
        if (!context.mounted) return;
        if (result['success'] == true) {
          Navigator.pop(context);
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Row(children: [
              ...List.generate(rating, (_) => const Icon(Icons.star_rounded, color: Colors.white, size: 14)),
              const SizedBox(width: 8),
              const Expanded(child: Text('Thank you for your feedback!')),
            ]),
            backgroundColor: AppColors.brandGreen,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ));
          onRefresh?.call();
        } else {
          AppMessages.error(context, AppMessages.serverMessage(result['message'],
              fallback: 'We couldn\'t submit your feedback. Please try again.'));
        }
      },
    ),
  );
}

void _showCancelSheet(BuildContext context, BookingModel booking, bool chargeApplies, VoidCallback? onCancelled) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _CancelSheet(
      booking: booking,
      chargeApplies: chargeApplies,
      onConfirm: (reason) async {
        final result = await ApiService.cancelBooking(booking.bookingIdNum!, reason: reason);
        if (!context.mounted) return;
        if (result['success'] == true) {
          Navigator.pop(context);
          final refund = (result['refund_amount'] as num?)?.toDouble() ?? 0;
          final charge = (result['service_charge_applied'] as num?)?.toDouble() ?? 0;
          String msg = 'Booking cancelled.';
          if (refund > 0) msg += ' Refund of ₹${refund.toInt()} will be processed.';
          if (result['service_charge_transferred'] == true) {
            msg += ' Service charge transferred to your family member\'s booking.';
          } else if (charge > 0) {
            msg += ' ₹${charge.toInt()} service charge deducted.';
          }
          // The cancellation worked, so it is shown as a success, not an error.
          AppMessages.success(context, msg);
          onCancelled?.call();
        } else {
          AppMessages.error(context, AppMessages.serverMessage(result['message'],
              fallback: 'We couldn\'t cancel the booking. Please try again.'));
        }
      },
    ),
  );
}


void _showRescheduleSheet(BuildContext context, BookingModel booking, VoidCallback? onRescheduled) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _RescheduleSheet(
      booking: booking,
      onConfirm: (collectionDate, availableSlotId, slotLabel) async {
        final result = await ApiService.rescheduleBooking(
          booking.bookingIdNum!,
          collectionDate: collectionDate,
          availableSlotId: availableSlotId,
        );
        if (!context.mounted) return;
        if (result['success'] == true) {
          Navigator.pop(context);
          AppMessages.success(context, 'Booking rescheduled to $collectionDate at $slotLabel');
          onRescheduled?.call();
        } else {
          AppMessages.error(context, AppMessages.serverMessage(result['message'],
              fallback: 'We couldn\'t reschedule the booking. Please try again.'));
        }
      },
    ),
  );
}

class _RescheduleSheet extends StatefulWidget {
  final BookingModel booking;
  final Future<void> Function(String collectionDate, int availableSlotId, String slotLabel) onConfirm;
  const _RescheduleSheet({required this.booking, required this.onConfirm});

  @override
  State<_RescheduleSheet> createState() => _RescheduleSheetState();
}

class _RescheduleSheetState extends State<_RescheduleSheet> {
  DateTime? _date;
  Map<String, dynamic>? _slot; // {time_slot_id, label, time, remaining}
  List<Map<String, dynamic>> _slots = [];
  static const _noSlotsText = 'No slots available for this date.';
  bool _loadingSlots = false;
  bool _submitting   = false;
  String _slotError  = '';

  String _toApiDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  String _fmtDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    const days   = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    return '${days[d.weekday - 1]}, ${d.day} ${months[d.month]} ${d.year}';
  }

  Future<void> _pickDate() async {
    final now    = DateTime.now();
    final picked = await showDatePicker(
      context:     context,
      initialDate: _date ?? now,
      firstDate:   now,
      lastDate:    now.add(const Duration(days: 30)),
      helpText:    'SELECT NEW DATE',
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
            primary: Color(0xFF1565C0), onPrimary: Colors.white, surface: Colors.white,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null) {
      setState(() { _date = picked; _slot = null; _slots = []; _slotError = ''; });
      _loadSlots(picked);
    }
  }

  Future<void> _loadSlots(DateTime date) async {
    setState(() { _loadingSlots = true; _slotError = ''; });
    try {
      final branchId   = widget.booking.branch?.id ?? '';
      final slotType   = widget.booking.mode == 'Home Collection' ? 'home_collection' : 'lab_visit';
      final uri = Uri.parse('${AppConstants.serverUrl}/api/slots').replace(queryParameters: {
        'branch_id': branchId,
        'date':      _toApiDate(date),
        'slot_type': slotType,
      });
      final res  = await http.get(uri).timeout(const Duration(seconds: 10));
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      if (!mounted) return;
      if (res.statusCode == 200 && body['success'] == true) {
        final list = (body['slots'] as List).cast<Map<String, dynamic>>();
        setState(() {
          _slots        = list;
          _loadingSlots = false;
          _slotError    = list.isEmpty ? _noSlotsText : '';
        });
      } else {
        setState(() { _loadingSlots = false; _slotError = AppMessages.serverMessage(body['message'],
            fallback: 'We couldn\'t load the available slots. Please try again.'); });
      }
    } catch (e) {
      if (mounted) setState(() { _loadingSlots = false; _slotError = AppMessages.friendlyError(e); });
    }
  }

  Future<void> _submit() async {
    if (_date == null || _slot == null || _submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onConfirm(_toApiDate(_date!), _slot!['time_slot_id'] as int, _slot!['label'] as String);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return CustomerThemeScope(
      child: CxSheetFrame(
      title: 'Reschedule Booking',
      subtitle: 'Current: ${widget.booking.timeSlot} · ${_fmtDate(widget.booking.date)}',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Date picker
          Material(
            color: _date != null ? CxColors.brandSurface : Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: CxRadius.mdAll,
              side: BorderSide(color: _date != null ? CxColors.brand : CxColors.border,
                  width: _date != null ? 1.5 : 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
            onTap: _pickDate,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              child: Row(children: [
                Icon(Icons.event_outlined, size: 20,
                    color: _date != null ? CxColors.brand : CxColors.textHint),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(_date != null ? _fmtDate(_date!) : 'Select new date',
                      style: TextStyle(fontSize: 15,
                          fontWeight: _date != null ? FontWeight.w600 : FontWeight.w400,
                          color: _date != null ? CxColors.textPrimary : CxColors.textHint)),
                ),
                const Icon(Icons.keyboard_arrow_down_rounded, color: CxColors.textHint),
              ]),
            ),
            ),
          ),

          const SizedBox(height: CxSpace.lg),

          // Slots
          if (_loadingSlots)
            const CxSlotGridSkeleton(
                count: 6, spacing: 8, minHeight: 44, verticalPadding: 11, fontSize: 14)
          else if (_slotError == _noSlotsText)
            CxBanner(tone: CxTone.error, message: _slotError)
          else if (_slotError.isNotEmpty)
            CxRetryBanner(message: _slotError, onRetry: () => _loadSlots(_date!))
          else if (_slots.isNotEmpty) ...[
            const Text('Choose a time', style: CxText.label),
            const SizedBox(height: CxSpace.sm),
            Wrap(
              spacing: 8, runSpacing: 8,
              children: _slots.map((s) {
                final selected = _slot?['time_slot_id'] == s['time_slot_id'];
                return Semantics(
                  button: true,
                  selected: selected,
                  child: Material(
                  color: selected ? CxColors.brand : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: CxRadius.mdAll,
                    side: BorderSide(
                        color: selected ? CxColors.brand : CxColors.border,
                        width: selected ? 1.5 : 1),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                  onTap: () => setState(() => _slot = s),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                    child: Text(s['label'] as String,
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600,
                            color: selected ? Colors.white : CxColors.textPrimary)),
                    ),
                  ),
                  ),
                  ),
                );
              }).toList(),
            ),
          ],

          const SizedBox(height: CxSpace.xl),
          CxButton(
            onPressed: (_date != null && _slot != null && !_submitting) ? _submit : null,
            loading: _submitting,
            icon: Icons.edit_calendar_outlined,
            label: 'Confirm Reschedule',
          ),
        ],
      ),
      ),
    );
  }
}

// ─── Booking Card ─────────────────────────────────────────────────────────────

class _BookingCard extends StatelessWidget {
  final BookingModel booking;
  final bool chargeApplies;
  final VoidCallback onTap;
  final VoidCallback? onFeedbackSubmitted;
  final VoidCallback? onCancelled;
  const _BookingCard({required this.booking, required this.chargeApplies, required this.onTap, this.onFeedbackSubmitted, this.onCancelled});

  String _shortDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${d.day} ${months[d.month]}';
  }

  bool _slotHasPassed(BookingModel b) {
    final now = DateTime.now();
    final bookingDay = DateTime(b.date.year, b.date.month, b.date.day);
    final today      = DateTime(now.year, now.month, now.day);
    if (bookingDay != today) return false; // past dates already blocked by date check
    if (b.timeSlot == 'Not specified') return false;
    try {
      final parts     = b.timeSlot.trim().split(' ');
      final timeParts = parts[0].split(':');
      int hour        = int.parse(timeParts[0]);
      final minute    = int.parse(timeParts[1]);
      final isPm      = parts[1].toUpperCase() == 'PM';
      if (isPm && hour != 12) hour += 12;
      if (!isPm && hour == 12) hour = 0;
      final slotDt = DateTime(b.date.year, b.date.month, b.date.day, hour, minute);
      return now.isAfter(slotDt);
    } catch (_) {
      return false;
    }
  }

  Color _statusColor(String s) {
    switch (s) {
      case 'Completed':             return AppColors.brandGreen;
      case 'Sample Collected':      return AppColors.brandGreen;
      case 'Handed to Lab':         return AppColors.brandGreen;
      case 'Handed to Lab Pending': return AppColors.brandGreen;
      case 'Phlebotomist Arrived':    return AppColors.brandGreen;
      case 'Phlebotomist On the Way': return const Color(0xFF1565C0);
      case 'Collection In Progress': return const Color(0xFFE65100);
      case 'Confirmed':             return const Color(0xFF1565C0);
      case 'Phlebotomist Allocated':  return const Color(0xFF1565C0);
      case 'In Progress':           return const Color(0xFF1565C0);
      case 'Cancelled':             return const Color(0xFFD32F2F);
      case 'Upcoming':              return const Color(0xFF1565C0);
      default:                      return const Color(0xFFE65100);
    }
  }

  IconData _statusIcon(String s) {
    switch (s) {
      case 'Completed':             return Icons.check_circle_outline;
      case 'Sample Collected':      return Icons.science_outlined;
      case 'Handed to Lab':         return Icons.local_shipping_outlined;
      case 'Handed to Lab Pending': return Icons.local_shipping_outlined;
      case 'Phlebotomist Arrived':    return Icons.door_front_door_outlined;
      case 'Phlebotomist On the Way': return Icons.directions_bike_rounded;
      case 'Collection In Progress': return Icons.science_outlined;
      case 'Confirmed':             return Icons.event_available_outlined;
      case 'Phlebotomist Allocated':  return Icons.assignment_ind_outlined;
      case 'In Progress':           return Icons.directions_run_rounded;
      case 'Cancelled':             return Icons.cancel_outlined;
      case 'Upcoming':              return Icons.event_available_outlined;
      default:                      return Icons.hourglass_empty_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final sc = _statusColor(booking.status);
    final isHome = booking.mode == 'Home Collection';
    final today = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
    final openStatus = const {'Pending', 'Upcoming', 'Confirmed', 'Phlebotomist Allocated'}
        .contains(booking.status);
    final isDone = const {'Completed', 'Sample Collected', 'Handed to Lab', 'Handed to Lab Pending', 'collected'}
        .contains(booking.status);
    final showTrack = isHome && booking.status != 'Cancelled';
    final canReschedule = booking.canReschedule &&
        openStatus &&
        !booking.date.isBefore(today) &&
        !_slotHasPassed(booking) &&
        (booking.collectionStatus == null || booking.collectionStatus == 'assigned');
    // Cancel: before the technician starts the journey (the server refuses
    // from en_route on).
    final canCancel = openStatus &&
        !booking.date.isBefore(today) &&
        !_slotHasPassed(booking) &&
        !const {'en_route', 'arrived', 'collection_started', 'otp_verified', 'sample_collected',
                'handed_to_lab', 'handed_to_lab_pending', 'collected', 'completed',
                'all_collected', 'cancelled'}
            .contains(booking.collectionStatus);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          borderRadius: CxRadius.lgAll,
          boxShadow: [BoxShadow(color: Color(0x0D000000), blurRadius: 10, offset: Offset(0, 2))],
        ),
        child: Material(
        color: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: CxRadius.lgAll,
          side: BorderSide(color: CxColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
        onTap: onTap,
          child: Column(
            children: [
              // Status strip at top
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                color: sc.withValues(alpha: 0.08),
                child: Row(
                  children: [
                    Icon(_statusIcon(booking.status), size: 16, color: sc),
                    const SizedBox(width: 6),
                    // Expanded (not Flexible + Spacer) so the reference
                    // number sits right in the corner.
                    Expanded(
                      child: Text(booking.status,
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: sc)),
                    ),
                    const SizedBox(width: CxSpace.sm),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (booking.bookingRef != null)
                          Text('Booking No: ${booking.bookingRef!}',
                              style: CxText.caption.copyWith(fontWeight: FontWeight.w600)),
                        if (booking.referenceNo != null)
                          Text('Ref No: ${booking.referenceNo!}', style: CxText.caption),
                      ],
                    ),
                  ],
                ),
              ),

              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Left date/time box + right patient & tests
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Date/time block
                        Container(
                          width: 70,
                          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                          decoration: BoxDecoration(
                            color: sc.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                booking.timeSlot,
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: sc),
                                textAlign: TextAlign.center,
                                maxLines: 2,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _shortDate(booking.date),
                                style: const TextStyle(fontSize: 11, color: CxColors.textSecondary),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        // Patient name, mode icon, test chips
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(booking.member.name,
                                        style: CxText.cardTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  ),
                                  const SizedBox(width: CxSpace.sm),
                                  Tooltip(
                                    message: booking.mode,
                                    child: Icon(
                                      isHome ? Icons.home_outlined : Icons.local_hospital_outlined,
                                      size: 18,
                                      color: AppColors.brandGreen,
                                      semanticLabel: booking.mode,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  ...booking.tests.take(2).map((t) => CxChip(
                                    label: t.name,
                                    tone: t.type == 'package' ? CxTone.brand : CxTone.info,
                                  )),
                                  if (booking.tests.length > 2)
                                    CxChip(label: '+${booking.tests.length - 2} more', tone: CxTone.neutral),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 10),
                    const Divider(height: 1),
                    const SizedBox(height: 8),

                    // Row 1: Paid · Track · View
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Paid: ₹${booking.paidAmount.toInt()}',
                                  style: const TextStyle(
                                      fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
                              if (booking.paymentType == 'service_charge')
                                Text('Due: ₹${(booking.grandTotal - booking.paidAmount).toInt()}',
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: CxColors.warning)),
                              if ((booking.refundAmount ?? 0) > 0 || (booking.actualRefundAmount ?? 0) > 0)
                                Builder(builder: (context) {
                                  final displayRefund = (booking.actualRefundAmount != null && booking.actualRefundAmount! > 0)
                                      ? booking.actualRefundAmount!
                                      : booking.refundAmount!;
                                  return Text(
                                    booking.refundStatus == 'processed'
                                        ? 'Refund ₹${displayRefund.toInt()} credited'
                                        : booking.refundStatus == 'initiated'
                                            ? 'Refund ₹${displayRefund.toInt()} initiated'
                                            : 'Refund ₹${displayRefund.toInt()} pending',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: booking.refundStatus == 'processed' || booking.refundStatus == 'initiated'
                                          ? AppColors.brandGreen
                                          : CxColors.warning,
                                    ),
                                  );
                                }),
                            ],
                          ),
                        ),
                        if (showTrack) ...[
                          const SizedBox(width: 8),
                          _TrackPill(
                            onTap: () => showModalBottomSheet(
                              context: context,
                              isScrollControlled: true,
                              backgroundColor: Colors.transparent,
                              builder: (_) => SizedBox(
                                height: MediaQuery.of(context).size.height * 0.95,
                                child: ClipRRect(
                                  borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                                  child: OrderDetailsScreen(booking: booking),
                                ),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 8),
                        const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('View',
                                style: TextStyle(fontSize: 13, color: AppColors.brandGreen, fontWeight: FontWeight.w600)),
                            Icon(Icons.chevron_right_rounded, size: 18, color: AppColors.brandGreen),
                          ],
                        ),
                      ],
                    ),

                    // Row 2: Reschedule · Cancel (with text, only when allowed)
                    if (canReschedule || canCancel) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          if (canReschedule)
                            Expanded(
                              child: _ActionPill(
                                icon: Icons.edit_calendar_outlined,
                                label: 'Reschedule',
                                color: CxColors.info,
                                onTap: () => _showRescheduleSheet(context, booking, onCancelled),
                              ),
                            ),
                          if (canReschedule && canCancel) const SizedBox(width: 8),
                          if (canCancel)
                            Expanded(
                              child: _ActionPill(
                                icon: Icons.cancel_outlined,
                                label: 'Cancel',
                                color: CxColors.error,
                                onTap: () => _showCancelSheet(context, booking, chargeApplies, onCancelled),
                              ),
                            ),
                        ],
                      ),
                    ],

                    // Rate (done, not yet rated)
                    if (isDone && booking.rating == null) ...[
                      const SizedBox(height: 8),
                      _CardAction(
                        icon: Icons.star_border_rounded,
                        label: 'Rate your experience',
                        tone: CxTone.warning,
                        onTap: () => _showFeedback(context, booking, onRefresh: onFeedbackSubmitted),
                      ),
                    ],

                    // Existing rating
                    if (isDone && booking.rating != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: const BoxDecoration(
                          color: CxColors.brandSurface,
                          borderRadius: CxRadius.mdAll,
                        ),
                        child: Semantics(
                          label: 'You rated ${booking.rating ?? 0} out of 5',
                          excludeSemantics: true,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              ...List.generate(5, (i) => Icon(
                                i < (booking.rating ?? 0) ? Icons.star_rounded : Icons.star_border_rounded,
                                size: 18,
                                color: i < (booking.rating ?? 0) ? const Color(0xFFFFB300) : AppColors.divider,
                              )),
                              const SizedBox(width: 8),
                              const Text('Thank you!',
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.brandGreen)),
                            ],
                          ),
                        ),
                      ),
                    ],


                  ],
                ),
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

// Small "◎ Journey" pill on the booking card's amount row.
class _TrackPill extends StatelessWidget {
  final VoidCallback onTap;
  const _TrackPill({required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: CxTone.brand.surface,
        borderRadius: CxRadius.pill,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Semantics(
            button: true,
            label: 'Journey',
            excludeSemantics: true,
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.radar_rounded, size: 16, color: AppColors.brandGreen),
                SizedBox(width: 5),
                Text('Journey',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
              ]),
            ),
          ),
        ),
      );
}

// Compact icon-only circle button for Reschedule / Cancel on the action row.
class _ActionPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _ActionPill({required this.icon, required this.label, required this.color, required this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: color.withValues(alpha: 0.35)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
            ],
          ),
        ),
      );
}

// A tinted action inside a booking card (rate, reschedule, cancel) —
// 38px tall with a ripple.
class _CardAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final CxTone tone;
  final VoidCallback onTap;
  const _CardAction({required this.icon, required this.label, required this.tone, required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: tone.surface,
        borderRadius: CxRadius.mdAll,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 38,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17, color: tone.color),
                const SizedBox(width: 6),
                Text(label, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: tone.color)),
              ],
            ),
          ),
        ),
      );
}

// ─── Booking Detail Sheet ─────────────────────────────────────────────────────

class _BookingDetailSheet extends StatefulWidget {
  final BookingModel booking;
  final VoidCallback? onPaymentSuccess;
  const _BookingDetailSheet({required this.booking, this.onPaymentSuccess});

  @override
  State<_BookingDetailSheet> createState() => _BookingDetailSheetState();
}

class _BookingDetailSheetState extends State<_BookingDetailSheet>
    with WidgetsBindingObserver {
  bool _isProcessing = false;

  // Live technician state — refreshed on demand
  String? _collectionStatus;
  String? _technicianName;
  String? _technicianMobile;
  String? _technicianPhoto;
  int?    _technicianId;
  double? _patientLat;
  double? _patientLng;
  bool    _isTechRefreshing = false;

  StreamSubscription<BookingAcceptedEvent>? _acceptedSub;
  StreamSubscription<int>? _enRouteSub;
  StreamSubscription<int>? _arrivedSub;
  StreamSubscription<int>? _collectedSub;
  StreamSubscription<bool>? _connectedSub;

  bool _billBusy = false;
  Uint8List? _cachedBillBytes;
  Map<String, dynamic>? _cachedLetterhead;

  Future<Map<String, dynamic>> _fetchLetterhead() async {
    _cachedLetterhead ??= await ApiService.getLetterhead();
    return _cachedLetterhead ?? {};
  }

  Future<pw.ImageProvider?> _loadImageUrl(String? url) async {
    if (url == null || url.isEmpty) return null;
    try {
      final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) return pw.MemoryImage(res.bodyBytes);
    } catch (_) {}
    return null;
  }

  Future<Uint8List> _generateBillPdf(BookingModel b) async {
    final font       = await PdfGoogleFonts.notoSansRegular();
    final fontBold   = await PdfGoogleFonts.notoSansBold();
    final fontItalic = await PdfGoogleFonts.notoSansItalic();

    final lh = await _fetchLetterhead();

    final barColor      = PdfColor.fromHex((lh['bar_color'] as String?)      ?? '#2E7D32');
    final titleColor    = PdfColor.fromHex((lh['title_color'] as String?)    ?? '#387738');
    final subtitleColor = PdfColor.fromHex((lh['subtitle_color'] as String?) ?? '#EF7C00');
    final showTopBar    = lh['show_top_bar']    as bool? ?? true;
    final showBottomBar = lh['show_bottom_bar'] as bool? ?? true;
    final headerMode    = (lh['header_mode'] as String?) ?? 'fields';

    final title       = (lh['title']       as String?) ?? 'Microbiological Laboratory';
    final subtitle    = (lh['subtitle']    as String?) ?? '';
    final infoLine    = (lh['info_line']   as String?) ?? '';
    final addressLine = (lh['address_line'] as String?) ?? '';
    final footerCompany   = (lh['footer_company']   as String?) ?? '';
    final footerSignatory = (lh['footer_signatory'] as String?) ?? '';

    // Load images
    final bannerImage = headerMode == 'banner'
        ? await _loadImageUrl(lh['banner_url'] as String?)
        : null;
    final logoImage  = await _loadImageUrl(lh['logo_url']  as String?);
    final badgeImage = await _loadImageUrl(lh['badge_url'] as String?);

    final doc   = pw.Document();
    final green = barColor;

    pw.TextStyle base({bool bold = false, bool italic = false, double size = 10, PdfColor? color}) =>
        pw.TextStyle(font: bold ? fontBold : (italic ? fontItalic : font), fontSize: size, color: color);

    // Header widget
    pw.Widget buildHeader() {
      if (headerMode == 'banner' && bannerImage != null) {
        return pw.Padding(
          padding: const pw.EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: pw.Image(bannerImage, fit: pw.BoxFit.contain),
        );
      }
      // Fields mode: [logo?] center-text [badge?]
      // Balancing spacers keep center text truly centered when only one side has an image.
      const double imgSize = 56;
      const double imgGap  = 8;
      final bool hasLogo  = logoImage  != null;
      final bool hasBadge = badgeImage != null;

      return pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.center,
          children: [
            if (hasLogo) ...[
              pw.Image(logoImage, width: imgSize, height: imgSize, fit: pw.BoxFit.contain),
              pw.SizedBox(width: imgGap),
            ] else if (hasBadge)
              pw.SizedBox(width: imgSize + imgGap),
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.center,
                children: [
                  if (title.isNotEmpty)
                    pw.Text(title,
                        style: base(bold: true, size: 13, color: titleColor),
                        textAlign: pw.TextAlign.center),
                  if (subtitle.isNotEmpty) ...[
                    pw.SizedBox(height: 2),
                    pw.Text(subtitle,
                        style: base(size: 7, color: subtitleColor),
                        textAlign: pw.TextAlign.center),
                  ],
                  if (infoLine.isNotEmpty) ...[
                    pw.SizedBox(height: 3),
                    pw.Text(infoLine,
                        style: base(size: 7, color: PdfColors.grey700),
                        textAlign: pw.TextAlign.center),
                  ],
                  if (addressLine.isNotEmpty) ...[
                    pw.SizedBox(height: 2),
                    pw.Text(addressLine,
                        style: base(bold: true, size: 7),
                        textAlign: pw.TextAlign.center),
                  ],
                ],
              ),
            ),
            if (hasBadge) ...[
              pw.SizedBox(width: imgGap),
              pw.Image(badgeImage, width: imgSize, height: imgSize, fit: pw.BoxFit.contain),
            ] else if (hasLogo)
              pw.SizedBox(width: imgSize + imgGap),
          ],
        ),
      );
    }

    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4,
      margin: pw.EdgeInsets.zero,
      build: (ctx) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          if (showTopBar) pw.Container(height: 10, color: green),

          buildHeader(),

          // ── White content area ────────────────────────────────────────────
          pw.Expanded(
            child: pw.Padding(
              padding: const pw.EdgeInsets.symmetric(horizontal: 32, vertical: 16),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Center(child: pw.Text('RECEIPT', style: base(bold: true, size: 14))),
                  pw.SizedBox(height: 14),

                  pw.Table(
                    columnWidths: {
                      0: const pw.FixedColumnWidth(110),
                      1: const pw.FlexColumnWidth(),
                    },
                    children: [
                      _infoRow('Patient',        b.member.name, base: base),
                      _infoRow('Booking Type',   b.mode,         base: base),
                      _infoRow('Payment Method', b.paymentMode == 'RAZORPAY' ? 'Online' : b.paymentMode == 'CASH' ? 'Cash' : 'Pay Later', base: base),
                      _infoRow('Date',    '${b.date.day}/${b.date.month}/${b.date.year}', base: base),
                      _infoRow('Slot',    b.timeSlot,     base: base),
                      if (b.address != null) _infoRow('Address', b.address!, base: base),
                    ],
                  ),
                  pw.SizedBox(height: 14),

                  pw.Text('Tests / Packages', style: base(bold: true, size: 11)),
                  pw.SizedBox(height: 6),
                  pw.Table(
                    border: pw.TableBorder.all(color: PdfColors.grey300),
                    columnWidths: {0: const pw.FlexColumnWidth(3), 1: const pw.FlexColumnWidth(1)},
                    children: [
                      pw.TableRow(
                        decoration: pw.BoxDecoration(color: PdfColor.fromHex('#E8F5E9')),
                        children: [
                          pw.Padding(padding: const pw.EdgeInsets.all(6),
                              child: pw.Text('Test / Package', style: base(bold: true))),
                          pw.Padding(padding: const pw.EdgeInsets.all(6),
                              child: pw.Text('Amount', style: base(bold: true), textAlign: pw.TextAlign.right)),
                        ],
                      ),
                      ...b.tests.map((t) => pw.TableRow(children: [
                        pw.Padding(padding: const pw.EdgeInsets.all(6),
                            child: pw.Text(t.name, style: base())),
                        pw.Padding(padding: const pw.EdgeInsets.all(6),
                            child: pw.Text('Rs.${t.finalPrice.toInt()}', style: base(), textAlign: pw.TextAlign.right)),
                      ])),
                    ],
                  ),
                  pw.SizedBox(height: 14),

                  pw.Align(
                    alignment: pw.Alignment.centerRight,
                    child: pw.SizedBox(
                      width: 220,
                      child: pw.Column(children: [
                        _pdfSummaryRow('Tests Total', 'Rs.${b.testsTotal.toInt()}', base: base),
                        if (b.serviceCharge > 0)
                          _pdfSummaryRow(b.serviceChargeLabel, 'Rs.${b.serviceCharge.toInt()}', base: base),
                        if (b.additionalCharge > 0)
                          _pdfSummaryRow('Additional Charge', 'Rs.${b.additionalCharge.toInt()}', base: base),
                        if (b.discount > 0)
                          _pdfSummaryRow('Discount', '- Rs.${b.discount.toStringAsFixed(2)}', base: base),
                        pw.Divider(thickness: 0.8),
                        _pdfSummaryRow('Grand Total', 'Rs.${b.grandTotal.toInt()}', bold: true, base: base),
                        _pdfSummaryRow('Paid', 'Rs.${b.paidAmount.toInt()}', color: green, base: base),
                        if (b.amountDue > 0)
                          _pdfSummaryRow('Amount Due', 'Rs.${b.amountDue.toInt()}', color: PdfColors.orange800, base: base),
                      ]),
                    ),
                  ),

                  pw.Spacer(),

                  if (footerCompany.isNotEmpty || footerSignatory.isNotEmpty)
                    pw.Align(
                      alignment: pw.Alignment.centerRight,
                      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.end, children: [
                        if (footerCompany.isNotEmpty)
                          pw.Text(footerCompany, style: base(size: 9)),
                        pw.SizedBox(height: 24),
                        if (footerSignatory.isNotEmpty)
                          pw.Text(footerSignatory, style: base(size: 9)),
                      ]),
                    ),
                  pw.SizedBox(height: 12),
                ],
              ),
            ),
          ),

          if (showBottomBar) pw.Container(height: 10, color: green),
        ],
      ),
    ));
    return doc.save();
  }

  pw.TableRow _infoRow(String label, String value,
      {required pw.TextStyle Function({bool bold, bool italic, double size, PdfColor? color}) base}) =>
    pw.TableRow(children: [
      pw.Padding(
        padding: const pw.EdgeInsets.symmetric(vertical: 3),
        child: pw.Text(label, style: base(bold: true)),
      ),
      pw.Padding(
        padding: const pw.EdgeInsets.symmetric(vertical: 3),
        child: pw.Text(value, style: base()),
      ),
    ]);

  pw.Widget _pdfSummaryRow(String label, String value,
      {bool bold = false, PdfColor? color,
       required pw.TextStyle Function({bool bold, bool italic, double size, PdfColor? color}) base}) =>
    pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
      pw.Text(label, style: base(bold: bold)),
      pw.Text(value, style: base(bold: bold, color: color)),
    ]);

  Future<void> _downloadBill() async {
    if (_billBusy) return;
    setState(() => _billBusy = true);
    try {
      final bytes    = await _generateBillPdf(widget.booking);
      final filename = 'Bill_${widget.booking.referenceNo ?? widget.booking.id}.pdf';
      if (kIsWeb) {
        await Printing.sharePdf(bytes: bytes, filename: filename);
      } else {
        final dir  = await getTemporaryDirectory();
        final file = File('${dir.path}/$filename');
        await file.writeAsBytes(bytes);
        final result = await OpenFilex.open(file.path, type: 'application/pdf');
        if (result.type != ResultType.done && mounted) {
          await Printing.sharePdf(bytes: bytes, filename: filename);
        }
      }
    } catch (e) {
      debugPrint('[MyBookings] bill download failed: $e');
      if (mounted) {
        AppMessages.error(context, 'We couldn\'t download the bill. ${AppMessages.friendlyError(e)}');
      }
    } finally {
      if (mounted) setState(() => _billBusy = false);
    }
  }

  Future<void> _shareBill() async {
    if (_billBusy) return;
    setState(() => _billBusy = true);
    try {
      final bytes    = kIsWeb
          ? (_cachedBillBytes ?? await _generateBillPdf(widget.booking))
          : await _generateBillPdf(widget.booking);
      final filename = 'Bill_${widget.booking.referenceNo ?? widget.booking.id}.pdf';
      await Share.shareXFiles(
        [XFile.fromData(bytes, mimeType: 'application/pdf', name: filename)],
        subject: 'MicroLab Bill – ${widget.booking.referenceNo ?? widget.booking.id}',
      );
    } catch (e) {
      debugPrint('[MyBookings] bill share failed: $e');
      if (mounted) {
        AppMessages.error(context, 'We couldn\'t share the bill. ${AppMessages.friendlyError(e)}');
      }
    } finally {
      if (mounted) setState(() => _billBusy = false);
    }
  }

  // Per-test sample state from the technician's checklist, by product id:
  // (collected, reason). Loaded once the sheet opens; empty until then.
  Map<String, ({bool collected, String reason})> _sampleState = {};

  Future<void> _loadSampleState() async {
    final id = widget.booking.bookingIdNum;
    if (id == null) return;
    try {
      final items = await ApiService.getBookingItems(id);
      final map = <String, ({bool collected, String reason})>{};
      for (final i in items) {
        final s = i['item_status']?.toString().trim().toLowerCase() ?? '';
        map['${i['product_id']}'] = (
          collected: s == 'collected' || s == 'completed',
          reason: i['pending_reason']?.toString().trim() ?? '',
        );
      }
      if (mounted) setState(() => _sampleState = map);
    } catch (_) {/* the list simply shows no sample state */}
  }

  // "Sample collected" / "Not collected · <reason>" under a test; null when
  // the technician hasn't marked it.
  ({String text, Color color})? _sampleLine(TestModel t) {
    final s = _sampleState[t.id];
    if (s == null) return null;
    if (s.collected) return (text: 'Sample collected', color: CxColors.success);
    if (s.reason.isNotEmpty) return (text: 'Not collected · ${s.reason}', color: CxColors.warning);
    return null;
  }

  // The technician's sample-collection proof photo (home collection only).
  String?   _proofUrl;
  DateTime? _proofAt;

  Future<void> _loadCollectionProof() async {
    final id = widget.booking.bookingIdNum;
    if (id == null || widget.booking.mode != 'Home Collection') return;
    final doc = await ApiService.getCollectionProofPhoto(id);
    final url = doc?['file_path']?.toString();
    if (!mounted || url == null || url.isEmpty) return;
    setState(() {
      _proofUrl = url;
      _proofAt  = DateTime.tryParse(doc?['created_at']?.toString() ?? '')?.toLocal();
    });
  }

  String _proofTime(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
    final m = d.minute.toString().padLeft(2, '0');
    return '${d.day} ${months[d.month]}, $h:$m ${d.hour < 12 ? 'AM' : 'PM'}';
  }

  void _viewProofPhoto() {
    final url = _proofUrl;
    if (url == null) return;
    Navigator.push(context, MaterialPageRoute(
      builder: (_) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: const Text('Sample collection photo'),
        ),
        body: Center(
          child: InteractiveViewer(
            maxScale: 5,
            child: Image.network(url, fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Icon(
                  Icons.broken_image_outlined, color: Colors.white54, size: 48)),
          ),
        ),
      ),
    ));
  }

  Widget _proofPhotoCard() {
    return InkWell(
      onTap: _viewProofPhoto,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.divider),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(_proofUrl!, width: 64, height: 64, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(
                  width: 64, height: 64, color: AppColors.divider,
                  child: const Icon(Icons.image_not_supported_outlined, size: 24),
                )),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Sample collection photo',
                      style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                  const SizedBox(height: 4),
                  Text(
                    [
                      if (_technicianName != null && _technicianName!.isNotEmpty)
                        'Collected by $_technicianName',
                      if (_proofAt != null) _proofTime(_proofAt!),
                    ].join(' · '),
                    style: CxText.bodySecondary,
                  ),
                  const SizedBox(height: 2),
                  Text('Tap to view', style: CxText.bodySecondary.copyWith(color: AppColors.brandGreen)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _loadSampleState();
    _loadCollectionProof();
    // Seed from the snapshot passed in
    _collectionStatus  = widget.booking.collectionStatus;
    _technicianName    = widget.booking.technicianName;
    _technicianMobile  = widget.booking.technicianMobile;
    _technicianPhoto   = widget.booking.technicianPhoto;
    _technicianId      = widget.booking.technicianId;
    PhleboLogger.log('initState seed — bookingId=${widget.booking.bookingIdNum}'
        '  status="${widget.booking.status}"  collectionStatus="$_collectionStatus"'
        '  technicianName="$_technicianName"  technicianId=$_technicianId');
    _patientLat        = widget.booking.patientLat;
    _patientLng        = widget.booking.patientLng;
    WidgetsBinding.instance.addObserver(this);
    _acceptedSub  = SocketService.instance.onBookingAccepted.listen((_) => _refreshTechStatus());
    _enRouteSub   = SocketService.instance.onTechnicianEnRoute.listen((_) => _refreshTechStatus());
    _arrivedSub   = SocketService.instance.onTechnicianArrived.listen((_) => _refreshTechStatus());
    _collectedSub = SocketService.instance.onCollectionCompleted.listen((_) {
      _refreshTechStatus();
      _loadCollectionProof();
    });
    _connectedSub = SocketService.instance.onConnected.listen((_) => _refreshTechStatus());
    if (kIsWeb) {
      _fetchLetterhead().then((_) {
        _generateBillPdf(widget.booking)
            .then((b) { if (mounted) setState(() => _cachedBillBytes = b); })
            .catchError((_) {});
      }).catchError((_) {});
    }
  }

  final _resume = ResumeReloadGate();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_resume.shouldReload(state)) _refreshTechStatus();
  }

  Future<void> _refreshTechStatus() async {
    if (_isTechRefreshing || widget.booking.bookingIdNum == null) return;
    setState(() => _isTechRefreshing = true);
    await PhleboLogger.log('_refreshTechStatus — bookingId=${widget.booking.bookingIdNum}');
    try {
      final data = await ApiService.fetchBookingStatus(widget.booking.bookingIdNum!);
      await PhleboLogger.log('API response: $data');
      if (!mounted || data == null) {
        await PhleboLogger.log('data is null or unmounted — skipping update');
        return;
      }
      final rawName   = data['tech_name'];
      final rawStatus = data['collection_status'];
      await PhleboLogger.log('tech_name="$rawName"  collection_status="$rawStatus"'
          '  booking.status="${widget.booking.status}"');
      if (rawName == null || (rawName as String).isEmpty) {
        await PhleboLogger.log('⚠ tech_name missing/empty — will show "Finding Phlebotomist"');
      }
      setState(() {
        _collectionStatus = rawStatus as String? ?? _collectionStatus;
        _technicianName   = rawName   as String? ?? _technicianName;
        _technicianMobile = data['tech_mobile']        as String? ?? _technicianMobile;
        _technicianPhoto  = data['tech_photo']         as String? ?? _technicianPhoto;
        if (data['technician_id'] != null) {
          _technicianId = (data['technician_id'] as num).toInt();
        }
        if (data['collection_latitude'] != null) {
          _patientLat = double.tryParse(data['collection_latitude'].toString());
        }
        if (data['collection_longitude'] != null) {
          _patientLng = double.tryParse(data['collection_longitude'].toString());
        }
      });
      await PhleboLogger.log('after update: _technicianName="$_technicianName"'
          '  _collectionStatus="$_collectionStatus"');
    } catch (e, st) {
      await PhleboLogger.log('❌ error: $e\n$st');
    } finally {
      if (mounted) setState(() => _isTechRefreshing = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _acceptedSub?.cancel();
    _enRouteSub?.cancel();
    _arrivedSub?.cancel();
    _collectedSub?.cancel();
    _connectedSub?.cancel();
    clearRazorpay();
    super.dispose();
  }

  void _showEditTests() {
    if (b.bookingIdNum == null) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _EditTestsSheet(
        booking: b,
        onSaved: () {
          if (!mounted) return;
          Navigator.pop(context);
          widget.onPaymentSuccess?.call();
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('Booking updated successfully'),
            backgroundColor: AppColors.brandGreen,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ));
        },
      ),
    );
  }

  BookingModel get b => widget.booking;

  bool get _canEditTests {
    const blocked = {
      'en_route', 'arrived', 'collection_started', 'sample_collected', 'otp_verified',
      'handed_to_lab', 'handed_to_lab_pending',
    };
    if (b.collectionStatus != null && blocked.contains(b.collectionStatus)) return false;
    return b.status == 'Pending' || b.status == 'Confirmed' || b.status == 'Upcoming' ||
        b.status == 'Phlebotomist Allocated';
  }

  String _formatDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    const days = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    return '${days[d.weekday - 1]}, ${d.day} ${months[d.month]} ${d.year}';
  }

  bool get _paymentPending => b.status != 'Cancelled' && b.paymentStatus != 'paid' && b.grandTotal > 0;
  bool get _hasDueOnPaidBooking => b.status != 'Cancelled' && b.paymentStatus == 'paid' && b.amountDue > 0.5;
  bool get _prescriptionBlocking =>
      b.prescriptionImages.isNotEmpty && b.prescriptionStatus != 'verified';

  void _triggerPayment() {
    if (b.bookingIdNum == null) return;
    final amount = b.amountDue > 0 ? b.amountDue : b.grandTotal;
    setState(() => _isProcessing = true);

    openRazorpay(
      options: {
        'key':         AppConstants.razorpayKeyId,
        'amount':      (amount * 100).round(),
        'name':        'MicroLab',
        'description': b.tests.map((t) => t.name).join(', '),
        'prefill': {
          'contact': b.member.mobile,
          'name':    b.member.name,
        },
        'theme': {'color': '#0A5C4A'},
      },
      onSuccess: (paymentId) async {
        final ok = await ApiService.payBooking(
          bookingId:          b.bookingIdNum!,
          razorpayPaymentId:  paymentId,
          amount:             amount,
        );
        if (!mounted) return;
        setState(() => _isProcessing = false);
        if (ok) {
          Navigator.pop(context);
          widget.onPaymentSuccess?.call();
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('Payment successful! Booking confirmed.'),
            backgroundColor: AppColors.brandGreen,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ));
        } else {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('Payment recorded but confirmation failed. Contact support.'),
            backgroundColor: Colors.orange[700],
            behavior: SnackBarBehavior.floating,
          ));
        }
      },
      onError: (message) {
        if (!mounted) return;
        setState(() => _isProcessing = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(message == 'Payment cancelled' ? 'Payment cancelled' : 'Payment failed: $message'),
          backgroundColor: message == 'Payment cancelled' ? AppColors.textSecondary : Colors.red[700],
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ));
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return CustomerThemeScope(
      child: Align(
      alignment: Alignment.bottomCenter,
      child: Container(
      decoration: const BoxDecoration(
        color: AppColors.white,
        borderRadius: CxRadius.sheetTop,
      ),
      constraints: BoxConstraints(
        maxWidth: CxSize.sheetMaxWidth,
        maxHeight: MediaQuery.of(context).size.height * 0.88,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Handle
          const CxSheetHandleBar(),

          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(CxSpace.xl, 0, CxSpace.xl, CxSpace.md),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Booking Details', style: CxText.sheetTitle),
                      if (b.bookingRef != null || b.referenceNo != null)
                        Text.rich(
                          TextSpan(children: [
                            if (b.bookingRef != null)
                              TextSpan(text: 'Booking No: ${b.bookingRef!}'),
                            if (b.bookingRef != null && b.referenceNo != null)
                              const TextSpan(text: '  ·  '),
                            if (b.referenceNo != null)
                              TextSpan(text: 'Ref No: ${b.referenceNo!}'),
                          ]),
                          style: CxText.bodySecondary,
                        ),
                    ],
                  ),
                ),
                BookingStatusBadge(status: b.status),
              ],
            ),
          ),
          const Divider(height: 1),

          // Scrollable content
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(CxSpace.xl, CxSpace.lg, CxSpace.xl,
                  MediaQuery.of(context).padding.bottom + 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [

                  // Appointment info
                  _DetailSection(
                    title: 'Appointment',
                    rows: [
                      _DetailRow(Icons.person_outline, 'Customer', b.member.name),
                      if (b.doctorName != null && b.doctorName!.isNotEmpty)
                        _DetailRow(Icons.local_hospital_outlined, 'Doctor', b.doctorName!),
                      _DetailRow(Icons.event_outlined, 'Date', _formatDate(b.date)),
                      _DetailRow(Icons.schedule_outlined, 'Time', b.timeSlot),
                      _DetailRow(
                        b.mode == 'Home Collection' ? Icons.home_outlined : Icons.local_hospital_outlined,
                        'Mode', b.mode,
                      ),
                      if (b.isVip && b.selectedTechnician != null)
                        _DetailRow(Icons.medical_services_outlined, 'Phlebotomist', b.selectedTechnician!.name),
                      if (b.isVip)
                        const _DetailRow(Icons.star_rounded, 'Type', 'VIP Customer', valueColor: Color(0xFFFFB300)),
                      if (b.mode == 'Home Collection') ...[
                        if (b.address != null && b.address!.isNotEmpty)
                          _DetailRow(Icons.home_outlined, 'Collection Address', b.address!),
                        if (b.city != null || b.pincode != null)
                          _DetailRow(Icons.location_on_outlined, 'Area',
                            [b.city, b.pincode].where((s) => s != null && s.isNotEmpty).join(', ')),
                        if (b.collectionNotes != null && b.collectionNotes!.isNotEmpty)
                          _DetailRow(Icons.notes_outlined, 'Notes', b.collectionNotes!),
                      ] else ...[
                        if (b.branch != null)
                          _DetailRow(Icons.local_hospital_outlined, 'Branch', b.branch!.name),
                        if (b.branch?.address != null && b.branch!.address.isNotEmpty)
                          _DetailRow(Icons.location_on_outlined, 'Branch Address', b.branch!.address),
                        if (b.collectionNotes != null && b.collectionNotes!.isNotEmpty)
                          _DetailRow(Icons.notes_outlined, 'Notes', b.collectionNotes!),
                      ],
                    ],
                  ),

                  // Technician card — always shown for home collection
                  if (b.mode == 'Home Collection') ...[
                    const SizedBox(height: 16),
                    _TechnicianCard(
                      name:             _technicianName,
                      mobile:           _technicianMobile,
                      photoUrl:         _technicianPhoto,
                      collectionStatus: _collectionStatus,
                      isRefreshing:     _isTechRefreshing,
                      onRefresh:        b.bookingIdNum != null ? _refreshTechStatus : null,
                      onTrack: (_collectionStatus == 'en_route' && _technicianId != null && b.bookingIdNum != null)
                          ? () => Navigator.push(context, MaterialPageRoute(
                              builder: (_) => TrackingMapScreen(
                                bookingId:      b.bookingIdNum!,
                                patientId:      int.tryParse(b.member.id) ?? 0,
                                trackingId:     b.bookingIdNum!.toString(),
                                technicianId:   _technicianId!,
                                technicianName: _technicianName ?? '',
                                patientLat:     _patientLat,
                                patientLng:     _patientLng,
                                patientAddress: b.address ?? '',
                                isPatientView:  true,
                              ),
                            ))
                          : null,
                    ),
                  ],

                  if (_proofUrl != null) ...[
                    const SizedBox(height: 16),
                    _proofPhotoCard(),
                  ],

                  const SizedBox(height: 16),

                  // Tests
                  _DetailSection(
                    title: 'Tests & Packages (${b.tests.length})',
                    rows: b.tests.map((t) {
                      final line = _sampleLine(t);
                      return _DetailRow(
                        t.type == 'package' ? Icons.inventory_2_outlined : Icons.science_outlined,
                        t.name, '₹${t.finalPrice.toInt()}', valueBold: true,
                        note: line?.text, noteColor: line?.color,
                      );
                    }).toList(),
                  ),

                  // Pre-test instructions (only if any test has them)
                  Builder(builder: (context) {
                    final withInstr = b.tests
                        .where((t) => t.preInstructions != null)
                        .toList();
                    if (withInstr.isEmpty) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Preparation Instructions', style: CxText.sectionTitle),
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: const BoxDecoration(
                              color: CxColors.warningSurface,
                              borderRadius: CxRadius.mdAll,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: withInstr.map((t) => Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Icon(Icons.checklist_rounded,
                                        size: 18, color: CxColors.warning),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(t.name,
                                              style: CxText.body.copyWith(fontWeight: FontWeight.w600)),
                                          const SizedBox(height: 2),
                                          Text(t.preInstructions!, style: CxText.bodySecondary),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              )).toList(),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),

                  if (_canEditTests) ...[
                    const SizedBox(height: CxSpace.md),
                    CxButton.secondary(
                      onPressed: _showEditTests,
                      icon: Icons.edit_outlined,
                      label: 'Edit Tests / Packages',
                      compact: true,
                    ),
                  ],

                  const SizedBox(height: 16),

                  // Payment
                  _DetailSection(
                    title: 'Payment',
                    rows: [
                      _DetailRow(Icons.receipt_outlined, 'Tests Total', '₹${b.testsTotal.toInt()}'),
                      if (b.serviceChargeOnSpot && b.serviceChargeStatus != 'no_product')
                        _DetailRow(Icons.add_circle_outline, 'Service Charge', 'Collected on the spot')
                      else if (b.serviceCharge > 0)
                        _DetailRow(Icons.add_circle_outline, b.serviceChargeLabel, '+ ₹${b.serviceCharge.toInt()}'),
                      if (b.additionalCharge > 0)
                        _DetailRow(Icons.add_circle_outline,
                            'Additional Charge${(b.additionalChargeReason ?? '').isNotEmpty ? ' (${b.additionalChargeReason})' : ''}',
                            '+ ₹${b.additionalCharge.toInt()}'),
                      if (b.discount > 0)
                        _DetailRow(Icons.local_offer_outlined,
                            'Discount${(b.discountReason ?? '').isNotEmpty ? ' (${b.discountReason})' : ''}',
                            // A family discount is split, so it can have paise (₹33.33).
                            '− ₹${b.discount == b.discount.truncateToDouble() ? b.discount.toInt() : b.discount.toStringAsFixed(2)}',
                            valueColor: AppColors.brandGreen),
                      _DetailRow(Icons.calculate_outlined, 'Grand Total', '₹${b.grandTotal.toInt()}', valueBold: true),
                      _DetailRow(Icons.check_circle_outline, 'Paid',
                          '₹${b.paidAmount.toInt()}', valueColor: AppColors.brandGreen),
                      if (b.amountDue > 0)
                        _DetailRow(Icons.pending_outlined,
                            b.mode == 'Home Collection' ? 'Due at Collection' : 'Due at Lab',
                            '₹${b.amountDue.toInt()}', valueColor: CxColors.warning, valueBold: true),
                      if ((b.refundAmount ?? 0) > 0 || (b.actualRefundAmount ?? 0) > 0)
                        _DetailRow(
                          Icons.currency_rupee_rounded,
                          'Refund',
                          b.refundStatus == 'processed'
                              ? '₹${((b.actualRefundAmount ?? 0) > 0 ? b.actualRefundAmount! : b.refundAmount!).toInt()} credited'
                              : b.refundStatus == 'initiated'
                                  ? '₹${((b.actualRefundAmount ?? 0) > 0 ? b.actualRefundAmount! : b.refundAmount!).toInt()} initiated · 5–7 days'
                                  : '₹${((b.actualRefundAmount ?? 0) > 0 ? b.actualRefundAmount! : b.refundAmount!).toInt()} pending',
                          valueColor: b.refundStatus == 'processed'
                              ? AppColors.brandGreen
                              : b.refundStatus == 'initiated'
                                  ? AppColors.brandGreen
                                  : CxColors.warning,
                        ),
                    ],
                  ),

                  // Bill receipt actions — only when customer has paid something
                  if (b.paidAmount > 0) ...[
                  const SizedBox(height: 14),
                  Row(children: [
                    Expanded(
                      child: CxButton.secondary(
                        onPressed: _billBusy ? null : _downloadBill,
                        loading: _billBusy,
                        icon: Icons.download_outlined,
                        label: 'Download Bill',
                        compact: true,
                      ),
                    ),
                    const SizedBox(width: CxSpace.md),
                    Expanded(
                      child: CxButton.secondary(
                        onPressed: _billBusy ? null : _shareBill,
                        icon: Icons.share_outlined,
                        label: 'Share Bill',
                        compact: true,
                      ),
                    ),
                  ]),
                  ], // end paidAmount > 0

                  // Prescription section
                  if (b.prescriptionImages.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Text('Prescription', style: CxText.sectionTitle),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: CxRadius.mdAll,
                        border: Border.all(color: CxColors.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Status badge
                          Row(children: [
                            Icon(
                              b.prescriptionStatus == 'verified'
                                  ? Icons.verified_outlined
                                  : Icons.hourglass_top_rounded,
                              size: 18,
                              color: b.prescriptionStatus == 'verified'
                                  ? AppColors.brandGreen
                                  : CxColors.warning,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              b.prescriptionStatus == 'verified'
                                  ? 'Prescription Verified'
                                  : 'Awaiting Verification',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: b.prescriptionStatus == 'verified'
                                    ? AppColors.brandGreen
                                    : CxColors.warning,
                              ),
                            ),
                          ]),
                          const SizedBox(height: 12),
                          // Thumbnails
                          SizedBox(
                            height: 80,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: b.prescriptionImages.length,
                              separatorBuilder: (_, __) => const SizedBox(width: 8),
                              itemBuilder: (_, i) => ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.network(
                                  b.prescriptionImages[i],
                                  width: 80, height: 80,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                    width: 80, height: 80,
                                    color: AppColors.brandGreenSurface,
                                    child: const Icon(Icons.image_not_supported_outlined,
                                        color: AppColors.brandGreen, size: 28),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text('${b.prescriptionImages.length} image${b.prescriptionImages.length == 1 ? '' : 's'} uploaded',
                              style: CxText.caption),
                        ],
                      ),
                    ),
                  ],

                  // Pay Now button — only shown after prescription is verified (or no doc required)
                  if (_paymentPending && !_prescriptionBlocking) ...[
                    const SizedBox(height: CxSpace.xl),
                    CxButton(
                      onPressed: _isProcessing ? null : _triggerPayment,
                      loading: _isProcessing,
                      icon: Icons.payment_outlined,
                      label: 'Pay ₹${(b.amountDue > 0 ? b.amountDue : b.grandTotal).toInt()} via Razorpay',
                    ),
                  ],

                  // Pay Due button — shown when booking is paid but has an outstanding due amount
                  // (e.g. user added tests and chose "Pay Later")
                  if (_hasDueOnPaidBooking) ...[
                    const SizedBox(height: CxSpace.xl),
                    CxButton(
                      onPressed: _isProcessing ? null : _triggerPayment,
                      loading: _isProcessing,
                      icon: Icons.payment_outlined,
                      label: 'Pay Due ₹${b.amountDue.toInt()} via Razorpay',
                    ),
                  ],

                ],
              ),
            ),
          ),
        ],
      ),
      ),
      ),
    );
  }
}

// ─── Technician Card (always shown for Home Collection bookings) ───────────────

class _TechnicianCard extends StatelessWidget {
  final String? name;            // null = no technician assigned yet
  final String? mobile;
  final String? photoUrl;
  final String? collectionStatus;
  final VoidCallback? onTrack;   // non-null only when en_route + technicianId known
  final VoidCallback? onRefresh;
  final bool isRefreshing;

  const _TechnicianCard({
    this.name,
    this.mobile,
    this.photoUrl,
    this.collectionStatus,
    this.onTrack,
    this.onRefresh,
    this.isRefreshing = false,
  });

  bool get _assigned => name != null && name!.isNotEmpty;

  String get _statusLabel {
    switch (collectionStatus) {
      case 'assigned':           return 'Assigned';
      case 'en_route':           return 'On the way';
      case 'arrived':            return 'Arrived';
      case 'collection_started': return 'Collection Started';
      case 'otp_verified':        return 'Sample Collected';
      case 'sample_collected':   return 'Sample Collected';
      case 'handed_to_lab_pending': return 'Sample Submitted';
      case 'handed_to_lab':      return 'Handed to Lab';
      default:                   return 'Assigned';
    }
  }

  Color get _statusColor {
    switch (collectionStatus) {
      case 'en_route':           return const Color(0xFF1565C0);
      case 'arrived':            return AppColors.brandGreen;
      case 'collection_started': return const Color(0xFF6A1B9A);
      case 'otp_verified':        return AppColors.brandGreen;
      case 'sample_collected':   return AppColors.brandGreen;
      case 'handed_to_lab_pending': return AppColors.brandGreen;
      case 'handed_to_lab':      return AppColors.brandGreen;
      default:                   return AppColors.brandGreen;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('Phlebotomist Status', style: CxText.sectionTitle),
            const Spacer(),
            if (isRefreshing)
              const SizedBox(
                width: 44, height: 44,
                child: Center(
                  child: SizedBox(
                    width: 18, height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen),
                  ),
                ),
              )
            else
              CxIconButton(
                icon: Icons.refresh_rounded,
                tooltip: 'Refresh phlebotomist status',
                color: AppColors.brandGreen,
                onPressed: onRefresh,
              ),
          ],
        ),
        const SizedBox(height: CxSpace.sm),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: CxRadius.lgAll,
            border: Border.all(color: CxColors.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _assigned ? _assignedRow(context) : _pendingRow(),
              if (onTrack != null) ...[
                const SizedBox(height: CxSpace.md),
                CxButton(
                  onPressed: onTrack,
                  icon: Icons.my_location_rounded,
                  label: 'Track Live',
                  compact: true,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _pendingRow() {
    return Row(
      children: [
        Container(
          width: 52, height: 52,
          decoration: BoxDecoration(
            color: AppColors.brandGreenSurface,
            borderRadius: BorderRadius.circular(26),
          ),
          child: const Icon(Icons.person_search_outlined, size: 26, color: AppColors.brandGreen),
        ),
        const SizedBox(width: 14),
        const Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Finding Phlebotomist', style: CxText.cardTitle),
              SizedBox(height: 4),
              Text('A phlebotomist will be assigned shortly', style: CxText.bodySecondary),
            ],
          ),
        ),
      ],
    );
  }

  Widget _assignedRow(BuildContext context) {
    return Row(
      children: [
        CircleAvatar(
          radius: 26,
          backgroundColor: AppColors.brandGreenSurface,
          // Image.network's errorBuilder (unlike CircleAvatar.backgroundImage,
          // which has no load-failure fallback) lets a broken/404 photo URL
          // fall back to the person icon instead of rendering a blank circle.
          child: photoUrl != null && photoUrl!.isNotEmpty
              ? ClipOval(
                  child: Image.network(
                    photoUrl!,
                    width: 52,
                    height: 52,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        const Icon(Icons.person_outline, size: 26, color: AppColors.brandGreen),
                  ),
                )
              : const Icon(Icons.person_outline, size: 26, color: AppColors.brandGreen),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name!, style: CxText.cardTitle),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: _statusColor.withValues(alpha: 0.12),
                  borderRadius: CxRadius.pill,
                ),
                child: Text(_statusLabel,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600,
                        color: _statusColor)),
              ),
            ],
          ),
        ),
        if (mobile != null && mobile!.isNotEmpty &&
            collectionStatus != 'sample_collected' &&
            collectionStatus != 'handed_to_lab_pending' &&
            collectionStatus != 'handed_to_lab')
          CxIconButton(
            icon: Icons.phone_outlined,
            tooltip: 'Call phlebotomist',
            color: AppColors.brandGreen,
            background: CxColors.brandSurface,
            size: 48,
            onPressed: () => launchUrl(Uri(scheme: 'tel', path: mobile)),
          ),
      ],
    );
  }
}

class _DetailSection extends StatelessWidget {
  final String title;
  final List<_DetailRow> rows;
  const _DetailSection({required this.title, required this.rows});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: CxText.sectionTitle),
        const SizedBox(height: CxSpace.sm),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: CxRadius.lgAll,
            border: Border.all(color: CxColors.border),
          ),
          child: Column(
            children: rows.map((r) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(r.icon, size: 18, color: CxColors.textHint),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: r.note == null
                        ? Text(r.label, style: CxText.bodySecondary)
                        : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(r.label, style: CxText.bodySecondary),
                            const SizedBox(height: 2),
                            Text(r.note!,
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600,
                                    color: r.noteColor ?? CxColors.textSecondary)),
                          ]),
                  ),
                  Expanded(
                    flex: 3,
                    child: Text(r.value,
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: r.valueBold ? FontWeight.w700 : FontWeight.w500,
                            color: r.valueColor ?? CxColors.textPrimary),
                        textAlign: TextAlign.end),
                  ),
                ],
              ),
            )).toList(),
          ),
        ),
      ],
    );
  }
}

class _DetailRow {
  final IconData icon;
  final String label;
  final String value;
  final bool valueBold;
  final Color? valueColor;
  // Small line under the label (e.g. a test's sample state).
  final String? note;
  final Color? noteColor;
  const _DetailRow(this.icon, this.label, this.value,
      {this.valueBold = false, this.valueColor, this.note, this.noteColor});
}

// ─── Feedback Sheet ───────────────────────────────────────────────────────────

// ─── Cancel Sheet ─────────────────────────────────────────────────────────────

class _CancelSheet extends StatefulWidget {
  final BookingModel booking;
  final bool chargeApplies;
  final Future<void> Function(String? reason) onConfirm;
  const _CancelSheet({required this.booking, required this.chargeApplies, required this.onConfirm});

  @override
  State<_CancelSheet> createState() => _CancelSheetState();
}

class _CancelSheetState extends State<_CancelSheet> {
  static const _reasons = ['Changed plans', 'Emergency', 'Wrong booking', 'Other'];
  String? _reason;
  bool _submitting = false;

  Future<void> _submit() async {
    setState(() => _submitting = true);
    try {
      await widget.onConfirm(_reason);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final arrivedWarning = widget.chargeApplies;
    // CxSheetFrame keeps the sheet above the keyboard and the safe area.
    return CustomerThemeScope(
      child: CxSheetFrame(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const CxIconBadge(icon: Icons.cancel_outlined, tone: CxTone.error, size: 40),
            const SizedBox(width: CxSpace.md),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Cancel Booking', style: CxText.sheetTitle),
                Text('${widget.booking.member.name}${widget.booking.referenceNo != null ? ' · ${widget.booking.referenceNo}' : ''}',
                    style: CxText.bodySecondary),
              ]),
            ),
          ]),
          const SizedBox(height: CxSpace.lg),
          if (arrivedWarning) ...[
            const CxBanner(
              tone: CxTone.warning,
              message: 'The phlebotomist has arrived. A service charge will be deducted from your refund.',
            ),
            const SizedBox(height: 14),
          ],
          const Text('Reason (optional)', style: CxText.label),
          const SizedBox(height: CxSpace.sm),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _reasons.map((r) {
              final selected = _reason == r;
              return Semantics(
                button: true,
                selected: selected,
                child: Material(
                color: selected ? CxColors.errorSurface : Colors.white,
                shape: StadiumBorder(
                  side: BorderSide(color: selected ? CxColors.error : CxColors.border),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                onTap: () => setState(() => _reason = selected ? null : r),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  child: Text(r,
                      style: TextStyle(
                          fontSize: 13,
                          color: selected ? CxColors.error : CxColors.textPrimary,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500)),
                  ),
                ),
                ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: CxSpace.xl),
          Row(children: [
            Expanded(
              child: CxButton.secondary(
                onPressed: _submitting ? null : () => Navigator.pop(context),
                label: 'Go Back',
              ),
            ),
            const SizedBox(width: CxSpace.md),
            Expanded(
              child: CxButton.destructive(
                onPressed: _submitting ? null : _submit,
                loading: _submitting,
                label: 'Confirm Cancel',
              ),
            ),
          ]),
        ],
      ),
      ),
    );
  }
}

// ─── Feedback Sheet ───────────────────────────────────────────────────────────

class _FeedbackSheet extends StatefulWidget {
  final BookingModel booking;
  final Future<void> Function(int rating, String comment) onSubmit;
  final bool autoPrompt;
  const _FeedbackSheet({required this.booking, required this.onSubmit, this.autoPrompt = false});

  @override
  State<_FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<_FeedbackSheet> {
  int _rating = 0;
  int _hoveredRating = 0;
  final _commentCtrl = TextEditingController();
  bool _submitting = false;

  final List<String> _quickTags = [
    'On time', 'Professional', 'Friendly', 'Careful',
    'Clean kit', 'Quick process', 'Would recommend',
  ];
  final Set<String> _selectedTags = {};

  @override
  void dispose() {
    _commentCtrl.dispose();
    super.dispose();
  }

  String get _ratingLabel {
    switch (_rating) {
      case 1: return 'Poor';
      case 2: return 'Fair';
      case 3: return 'Good';
      case 4: return 'Very Good';
      case 5: return 'Excellent!';
      default: return 'Tap to rate';
    }
  }

  Color get _ratingColor {
    if (_rating <= 2) return const Color(0xFFD32F2F);
    if (_rating == 3) return const Color(0xFFE65100);
    return AppColors.brandGreen;
  }

  Future<void> _submit() async {
    if (_rating == 0) return;
    setState(() => _submitting = true);
    final comment = [
      ..._selectedTags,
      if (_commentCtrl.text.trim().isNotEmpty) _commentCtrl.text.trim(),
    ].join(', ');
    try {
      await widget.onSubmit(_rating, comment);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // CxSheetFrame keeps the sheet above the keyboard and the safe area.
    return CustomerThemeScope(
      child: CxSheetFrame(
        title: 'Rate your experience',
        subtitle: 'Phlebotomist visit on ${_formatDate(widget.booking.date)} · ${widget.booking.timeSlot}',
        centerTitle: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: CxSpace.sm),

            // Star rating
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(5, (i) {
                final starVal = i + 1;
                final filled = starVal <= (_hoveredRating > 0 ? _hoveredRating : _rating);
                return Semantics(
                  button: true,
                  selected: starVal <= _rating,
                  label: '$starVal star${starVal == 1 ? '' : 's'}',
                  child: GestureDetector(
                  onTap: () => setState(() => _rating = starVal),
                  onTapDown: (_) => setState(() => _hoveredRating = starVal),
                  onTapUp: (_) => setState(() => _hoveredRating = 0),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 150),
                      child: Icon(
                        filled ? Icons.star_rounded : Icons.star_border_rounded,
                        key: ValueKey('$starVal-$filled'),
                        size: 46,
                        color: filled ? const Color(0xFFFFB300) : AppColors.divider,
                      ),
                    ),
                  ),
                  ),
                );
              }),
            ),

            const SizedBox(height: 8),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Text(
                _ratingLabel,
                key: ValueKey(_rating),
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: _rating > 0 ? _ratingColor : AppColors.textHint),
              ),
            ),

            const SizedBox(height: CxSpace.xl),

            // Quick tags
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('What went well?', style: CxText.label),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _quickTags.map((tag) {
                final sel = _selectedTags.contains(tag);
                return CxFilterChip(
                  label: tag,
                  selected: sel,
                  icon: sel ? Icons.check_rounded : null,
                  onTap: () => setState(() {
                    sel ? _selectedTags.remove(tag) : _selectedTags.add(tag);
                  }),
                );
              }).toList(),
              ),
            ),

            const SizedBox(height: CxSpace.lg),

            // Comment
            TextField(
              controller: _commentCtrl,
              maxLines: 3,
              textCapitalization: TextCapitalization.sentences,
              style: CxText.body,
              decoration: const InputDecoration(
                hintText: 'Additional comments (optional)',
              ),
            ),

            const SizedBox(height: CxSpace.xl),

            // Submit
            CxButton(
              onPressed: _rating > 0 && !_submitting ? _submit : null,
              loading: _submitting,
              icon: Icons.send_rounded,
              label: 'Submit Feedback',
            ),
            if (widget.autoPrompt)
              TextButton(
                onPressed: _submitting ? null : () => Navigator.pop(context),
                child: const Text('Maybe later'),
              ),
          ],
        ),
      ),
    );
  }

  String _formatDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${d.day} ${months[d.month]} ${d.year}';
  }
}

// ─── Edit Tests Sheet ─────────────────────────────────────────────────────────

class _EditTestsSheet extends StatefulWidget {
  final BookingModel booking;
  final VoidCallback onSaved;
  const _EditTestsSheet({required this.booking, required this.onSaved});

  @override
  State<_EditTestsSheet> createState() => _EditTestsSheetState();
}

class _EditTestsSheetState extends State<_EditTestsSheet> {
  // Selected tests by id — the booking's current tests plus any the
  // customer adds. Kept apart from the loaded catalog page, so totals and
  // the saved items stay right whatever page or search is on screen.
  final Map<String, TestModel> _selectedTests = {};
  Iterable<String> get _selectedIds => _selectedTests.keys;
  Set<String> _initialIds = {};
  bool _loading = true;
  // The booking's own tests: always listed, so one unticked by mistake can be
  // ticked again even when the catalog didn't load.
  Map<String, TestModel> _bookingTests = {};
  // The last catalog page didn't load. Stays true during Retry: until a page
  // loads, the pager's items belong to an older search or filter.
  bool _catalogFailed = false;
  // The booking's own tests didn't load: they can't be shown as selected, so
  // Retry instead of a list where they look unselected.
  bool _currentTestsFailed = false;
  bool _saving = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';

  // Catalog: one page at a time, searched on the server.
  final PackagePager _pager = PackagePager();

  // Category filter chips
  List<({int id, String name})> _categories = [];
  int? _selectedCategoryId;
  bool _showOffersOnly = false;

  // Voice search
  final stt.SpeechToText _speech = stt.SpeechToText();
  bool _speechAvailable = false;
  bool _isListening = false;

  // Prescription upload (only shown when a selected test needs it)
  final List<Uint8List> _prescriptions = [];
  bool _isPicking = false;
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    _pager.addListener(_onPagerChanged);
    _loadTests();
    _searchCtrl.addListener(() {
      if (_searchCtrl.text == _searchQuery) return;
      setState(() => _searchQuery = _searchCtrl.text);
      _pager.setSearch(_searchCtrl.text);
    });
    _initVoice();
    _loadCategories();
  }

  Future<void> _initVoice() async {
    final available = await _speech.initialize();
    if (mounted) setState(() => _speechAvailable = available);
  }

  Future<void> _loadCategories() async {
    try {
      final cats = await ApiService.getPackageCategories();
      if (mounted) setState(() => _categories = cats);
    } catch (_) {}
  }

  void _toggleVoiceSearch() async {
    if (_isListening) {
      _speech.stop();
      setState(() => _isListening = false);
      return;
    }
    setState(() => _isListening = true);
    _speech.listen(
      onResult: (result) {
        final words = result.recognizedWords;
        _searchCtrl.text = words;
        _searchCtrl.selection = TextSelection.fromPosition(TextPosition(offset: words.length));
        _pager.setSearch(words);
      },
      listenOptions: stt.SpeechListenOptions(
        listenFor: const Duration(seconds: 10),
        pauseFor: const Duration(seconds: 3),
        listenMode: stt.ListenMode.search,
      ),
    );
  }

  void _showTestDetail(TestModel t, bool selected) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => TestDetailSheet(
        skeletonLoading: true,
        test: t,
        inCart: selected,
        onToggleCart: () {
          setState(() {
            if (_selectedTests.containsKey(t.id)) {
              _selectedTests.remove(t.id);
            } else {
              _selectedTests[t.id] = t;
            }
          });
          Navigator.pop(context);
        },
      ),
    );
  }

  void _onPagerChanged() {
    if (!mounted) return;
    setState(() {
      if (_pager.failed) {
        _catalogFailed = true;
      } else if (!_pager.loading) {
        _catalogFailed = false;
      }
    });
  }

  @override
  void dispose() {
    _pager.removeListener(_onPagerChanged);
    _pager.dispose();
    _searchCtrl.dispose();
    clearRazorpay();
    super.dispose();
  }

  // Loads the booking's current tests (by id) for preselection, and the
  // first catalog page, together.
  Future<void> _loadTests() async {
    setState(() { _loading = true; _currentTestsFailed = false; });
    final firstPage = _pager.refresh();
    try {
      // Real product_id matches (id != '0')
      final realIds = widget.booking.tests
          .where((t) => t.id != '0')
          .map((t) => t.id)
          .toSet();

      // Fallback: old bookings with product_id=0 — match by name, first occurrence only
      final fallbackNames = widget.booking.tests
          .where((t) => t.id == '0')
          .map((t) => t.name.toLowerCase())
          .toSet();

      final preselected = <String, TestModel>{};
      for (final t in await ApiService.getPackagesByIds(realIds)) {
        preselected[t.id] = t;
      }
      // No longer in the catalog: kept as booked (the server accepts a booked
      // test at its booked price), or saving would remove it.
      for (final t in widget.booking.tests) {
        if (t.id != '0') preselected.putIfAbsent(t.id, () => t);
      }
      for (final name in fallbackNames) {
        final page = await ApiService.getPackagesPage(search: name, limit: 10);
        final match = page.items.cast<TestModel?>().firstWhere(
          (t) => t!.name.toLowerCase() == name,
          orElse: () => null,
        );
        if (match != null) preselected[match.id] = match;
      }

      await firstPage;
      if (!mounted) return;
      setState(() {
        _selectedTests.addAll(preselected);
        _bookingTests = preselected;
        _initialIds = Set.from(preselected.keys);
        _loading = false;
      });
    } catch (_) {
      await firstPage;
      if (mounted) setState(() { _loading = false; _currentTestsFailed = true; });
    }
  }

  // Without a search, the booking's tests and the selected ones come first
  // (they may not be on the loaded page), then the catalog page. With a
  // search, only the server's matches.
  List<TestModel> get _filtered {
    final catalog = _catalogFailed ? const <TestModel>[] : _pager.items;
    if (_searchQuery.trim().isNotEmpty) return catalog;
    final first = {..._bookingTests, ..._selectedTests};
    return [
      ...first.values,
      ...catalog.where((t) => !first.containsKey(t.id)),
    ];
  }

  // Prescription is required only when the user added a NEW doc-required test
  // that was not part of the original booking.
  bool get _needsPrescription =>
      _selectedTests.values
          .where((t) => !_initialIds.contains(t.id))
          .any((t) => t.docRequired);

  double get _itemsTotal =>
      _selectedTests.values.fold(0.0, (s, t) => s + t.finalPrice);

  double get _serviceCharge =>
      widget.booking.mode == 'Home Collection' ? widget.booking.serviceCharge : 0.0;

  double get _total => _itemsTotal + _serviceCharge;

  void _showPresSourcePicker() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => CustomerThemeScope(
        child: CxSheetFrame(
        title: 'Upload prescription',
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _EditPresSourceTile(
            icon: Icons.camera_alt_outlined,
            title: 'Camera',
            subtitle: 'Take a photo now',
            onTap: () { Navigator.pop(ctx); _pickPres(ImageSource.camera); },
          ),
          const SizedBox(height: CxSpace.md),
          _EditPresSourceTile(
            icon: Icons.photo_library_outlined,
            title: 'Gallery',
            subtitle: 'Choose from your photos',
            onTap: () { Navigator.pop(ctx); _pickPres(ImageSource.gallery); },
          ),
        ]),
        ),
      ),
    );
  }

  Future<void> _pickPres(ImageSource source) async {
    if (_isPicking || _prescriptions.length >= 5) return;
    setState(() => _isPicking = true);
    try {
      if (source == ImageSource.gallery) {
        final images = await _picker.pickMultiImage(imageQuality: 80, maxWidth: 1600, maxHeight: 1600);
        if (images.isNotEmpty) {
          final toAdd = images.take(5 - _prescriptions.length);
          final bytes = await Future.wait(toAdd.map((f) => f.readAsBytes()));
          setState(() => _prescriptions.addAll(bytes));
        }
      } else {
        final img = await _picker.pickImage(source: ImageSource.camera, imageQuality: 80, maxWidth: 1600, maxHeight: 1600);
        if (img != null) {
          final bytes = await img.readAsBytes();
          setState(() => _prescriptions.add(bytes));
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _isPicking = false);
  }

  void _viewImage(int index) {
    Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(
      builder: (_) => _EditPresViewerPage(images: List.from(_prescriptions), initialIndex: index),
    ));
  }

  double get _diffAmount {
    final newItemsTotal = _itemsTotal;
    return newItemsTotal - (widget.booking.testsTotal > 0 ? widget.booking.testsTotal : _itemsTotal);
  }

  bool get _isPaid => widget.booking.paymentStatus == 'paid';

  // When paying now on a paid booking, charge enough to clear ALL outstanding (including
  // any prior amount_due), not just the delta in items. This prevents a leftover due after payment.
  double get _topUpAmount {
    if (!_isPaid || _diffAmount <= 0.5) return _diffAmount;
    final newTotal = widget.booking.grandTotal + _diffAmount;
    return (newTotal - widget.booking.paidAmount).clamp(0.0, double.infinity);
  }

  // True only when removing tests causes an actual overpayment (mirrors server logic).
  // If amount_due > 0, the removed test was unpaid — just reduces due, no refund.
  bool get _removalCausesRefund =>
      _diffAmount < -0.5 &&
      _isPaid &&
      widget.booking.paidAmount > (widget.booking.grandTotal + _diffAmount);

  // Actual refund = overpayment only, capped at what was paid.
  // e.g. paid=168, newTotal=124 → refund=44 (not the full 799 diff).
  double get _refundAmount {
    final newTotal = widget.booking.grandTotal + _diffAmount;
    return (widget.booking.paidAmount - newTotal).clamp(0.0, widget.booking.paidAmount);
  }

  Future<void> _save() async {
    if (_selectedIds.isEmpty || _saving || widget.booking.bookingIdNum == null) return;

    final selectedTests = _selectedTests.values.toList();
    final items = selectedTests.map((t) => {
      'packageId':  int.tryParse(t.id) ?? 0,
      'finalPrice': t.finalPrice,
    }).toList();

    // Additions on paid booking → let user choose pay now or pay later
    if (_diffAmount > 0.5 && _isPaid) {
      // _topUpAmount clears ALL outstanding (prior due + new additions), not just the delta.
      final topUp = _topUpAmount;
      final topUpStr = topUp.toStringAsFixed(0);
      final choice = await showDialog<String>(
        context: context,
        // Three choices, stacked with the main one on top (same results).
        builder: (_) => CxDialog(
          icon: Icons.add_card_outlined,
          title: 'Additional Amount',
          message: 'Your updated tests require ₹$topUpStr more. How would you like to pay?',
          actions: [
            CxButton.text(
              onPressed: () => Navigator.pop(context, null),
              label: 'Cancel',
              expand: true,
            ),
            CxButton.secondary(
              onPressed: () => Navigator.pop(context, 'later'),
              label: 'Pay Later',
              compact: true,
            ),
            CxButton(
              onPressed: () => Navigator.pop(context, 'now'),
              icon: Icons.payment_outlined,
              label: 'Pay ₹$topUpStr Now',
              compact: true,
            ),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      if (choice == 'now') {
        setState(() => _saving = true);
        openRazorpay(
          options: {
            'key':         AppConstants.razorpayKeyId,
            'amount':      (topUp * 100).round(),
            'name':        'MicroLab',
            'description': 'Top-up for added tests',
            'prefill':     {'contact': widget.booking.member.mobile},
            'theme':       {'color': '#0A5C4A'},
          },
          onSuccess: (paymentId) => _doSelfEdit(items, razorpayPaymentId: paymentId, topUpAmount: topUp),
          onError: (msg) {
            if (mounted) setState(() => _saving = false);
            if (!mounted) return;
            AppMessages.isPaymentCancelled(msg)
                ? AppMessages.info(context, AppMessages.paymentError(msg))
                : AppMessages.error(context, AppMessages.paymentError(msg));
          },
        );
        return;
      }
      // choice == 'later': pay at collection
      await _doSelfEdit(items, payDiffLater: true);
      return;
    }

    // Removals on paid booking → confirm refund dialog only if actually overpaid
    if (_removalCausesRefund) {
      final refundAmt = _refundAmount.toInt();
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (_) => CxDialog(
          icon: Icons.currency_rupee_rounded,
          title: 'Confirm Changes',
          message: 'Tests will be updated and ₹$refundAmt will be refunded to your original payment method within 5–7 business days.',
          actions: [
            CxButton.secondary(onPressed: () => Navigator.pop(context, false),
                label: 'Back', compact: true),
            CxButton(onPressed: () => Navigator.pop(context, true),
                label: 'Confirm', compact: true),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    await _doSelfEdit(items);
  }

  Future<void> _doSelfEdit(List<Map<String, dynamic>> items,
      {String? razorpayPaymentId, bool payDiffLater = false, double? topUpAmount}) async {
    if (!mounted) return;
    setState(() => _saving = true);
    try {
      final result = await ApiService.selfEditBookingItems(
        widget.booking.bookingIdNum!,
        items: items,
        razorpayPaymentId: razorpayPaymentId,
        payDiffLater: payDiffLater,
        topUpAmount: topUpAmount,
      );
      if (!mounted) return;
      if (result['success'] == true) {
        // Upload any collected prescriptions (non-fatal)
        if (_prescriptions.isNotEmpty) {
          try {
            final urls = <String>[];
            for (final bytes in _prescriptions) {
              final url = await ApiService.uploadFile(
                  bytes, 'pres_${DateTime.now().millisecondsSinceEpoch}.jpg');
              if (url != null) urls.add(url);
            }
            if (urls.isNotEmpty && mounted) {
              await ApiService.savePrescription(
                bookingId:    widget.booking.bookingIdNum!,
                patientId:    int.tryParse(widget.booking.member.id) ?? 0,
                bookingItemId: null,
                imageUrls:    urls,
              );
            }
          } catch (_) {}
        }
        if (!mounted) return;
        Navigator.pop(context);
        widget.onSaved();
        AppMessages.success(context, AppMessages.serverMessage(result['message'], fallback: 'Tests updated'));
      } else {
        setState(() => _saving = false);
        AppMessages.error(context, AppMessages.serverMessage(result['message'],
            fallback: 'We couldn\'t update your tests. Please try again.'));
      }
    } catch (e) {
      debugPrint('[EditTests] save failed: $e');
      if (!mounted) return;
      setState(() => _saving = false);
      AppMessages.error(context, 'We couldn\'t update your tests. ${AppMessages.friendlyError(e)}');
    }
  }

  Widget _buildPrescriptionSection() {
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: CxColors.border)),
        color: CxColors.warningSurface,
      ),
      padding: const EdgeInsets.fromLTRB(CxSpace.gutter, CxSpace.md, CxSpace.gutter, CxSpace.md),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.description_outlined, size: 18, color: CxColors.warning),
          const SizedBox(width: 6),
          const Text('Prescription',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: CxColors.textPrimary)),
          const Text(' *',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: CxColors.error)),
          const Spacer(),
          if (_prescriptions.isNotEmpty)
            Text('${_prescriptions.length}/5',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: CxColors.warning)),
        ]),
        const SizedBox(height: 2),
        const Text('Upload a valid prescription for the selected test(s)',
            style: CxText.bodySecondary),
        const SizedBox(height: 10),
        SizedBox(
          height: 104,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(top: 8),
            children: [
              ..._prescriptions.asMap().entries.map((e) => Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Stack(clipBehavior: Clip.none, children: [
                  GestureDetector(
                    onTap: () => _viewImage(e.key),
                    child: Container(
                      width: 88, height: 88,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.divider),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.memory(e.value, fit: BoxFit.cover),
                      ),
                    ),
                  ),
                  Positioned(bottom: 4, right: 4,
                    child: IgnorePointer(
                      child: Container(
                        width: 24, height: 24,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Icon(Icons.fullscreen_rounded, size: 15, color: Colors.white),
                      ),
                    ),
                  ),
                  Positioned(top: -8, right: -8, child: Semantics(
                    button: true,
                    label: 'Remove image',
                    child: GestureDetector(
                    onTap: () => setState(() => _prescriptions.removeAt(e.key)),
                    child: Container(
                      width: 28, height: 28,
                      decoration: BoxDecoration(
                        color: CxColors.error,
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2),
                      ),
                      child: const Icon(Icons.close_rounded, size: 14, color: Colors.white),
                    ),
                  ))),
                ]),
              )),
              if (_prescriptions.length < 5)
                Material(
                  color: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: CxRadius.mdAll,
                    side: BorderSide(color: CxColors.brand.withValues(alpha: 0.5), width: 1.5),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                  onTap: _isPicking ? null : _showPresSourcePicker,
                  child: SizedBox(
                    width: 88, height: 88,
                    child: _isPicking
                        ? const Center(child: SizedBox(width: 20, height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)))
                        : Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                            Icon(
                              _prescriptions.isEmpty ? Icons.upload_file_outlined : Icons.add_photo_alternate_outlined,
                              size: 28,
                              color: CxColors.brand,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _prescriptions.isEmpty ? 'Upload' : 'Add more',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: CxColors.brand,
                              ),
                            ),
                          ]),
                  ),
                  ),
                ),
            ],
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return CustomerThemeScope(
      // Keeps the sheet above the on-screen keyboard while searching.
      child: Padding(
      padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
      child: Align(
      alignment: Alignment.bottomCenter,
      child: Container(
      decoration: const BoxDecoration(
        color: AppColors.white,
        borderRadius: CxRadius.sheetTop,
      ),
      constraints: BoxConstraints(
        maxWidth: CxSize.sheetMaxWidth,
        maxHeight: (mq.size.height - mq.viewInsets.bottom) * 0.88,
      ),
      child: Column(
        children: [
          const CxSheetHandleBar(),
          Padding(
            padding: const EdgeInsets.fromLTRB(CxSpace.xl, 0, CxSpace.xl, CxSpace.md),
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Edit Tests / Packages', style: CxText.sheetTitle),
                      Text('Tap to select or deselect', style: CxText.bodySecondary),
                    ],
                  ),
                ),
                if (_selectedIds.isNotEmpty)
                  Text('₹${_total.toInt()}',
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800,
                          color: AppColors.brandGreen)),
              ],
            ),
          ),
          const Divider(height: 1),
          // Search bar + voice
          Padding(
            padding: const EdgeInsets.fromLTRB(CxSpace.gutter, CxSpace.md, CxSpace.gutter, 6),
            child: Container(
              height: 44,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: CxRadius.mdAll,
                border: Border.all(color: CxColors.border),
              ),
              child: TextField(
                controller: _searchCtrl,
                textInputAction: TextInputAction.search,
                style: CxText.body,
                decoration: InputDecoration(
                  hintText: _isListening ? 'Listening…' : 'Search tests & packages…',
                  hintStyle: TextStyle(
                    fontSize: 14,
                    color: _isListening ? CxColors.brand : CxColors.textHint,
                    fontStyle: _isListening ? FontStyle.italic : FontStyle.normal,
                  ),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20, color: CxColors.textHint),
                  suffixIcon: _speechAvailable
                      ? IconButton(
                          icon: Icon(
                            _isListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                            size: 20,
                            color: _isListening ? CxColors.brand : CxColors.textHint,
                          ),
                          tooltip: _isListening ? 'Stop listening' : 'Search by voice',
                          onPressed: _toggleVoiceSearch,
                        )
                      : null,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                  contentPadding: const EdgeInsets.symmetric(vertical: 11),
                ),
              ),
            ),
          ),
          // Category filter chips
          if (_categories.isNotEmpty)
            SizedBox(
              height: 32,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: CxSpace.gutter),
                children: [
                  _EditCategoryChip(
                    label: '🏷 Offers',
                    selected: _showOffersOnly,
                    onTap: () {
                      setState(() => _showOffersOnly = !_showOffersOnly);
                      _pager.setOffers(_showOffersOnly);
                    },
                  ),
                  const SizedBox(width: 6),
                  _EditCategoryChip(
                    label: 'All',
                    selected: _selectedCategoryId == null && !_showOffersOnly,
                    onTap: () {
                      setState(() { _selectedCategoryId = null; _showOffersOnly = false; });
                      _pager.setOffers(false);
                      _pager.setCategory(null);
                    },
                  ),
                  ..._categories.map((cat) => Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: _EditCategoryChip(
                      label: cat.name,
                      selected: _selectedCategoryId == cat.id,
                      onTap: () {
                        setState(() { _selectedCategoryId = cat.id; _showOffersOnly = false; });
                        _pager.setOffers(false);
                        _pager.setCategory(cat.id);
                      },
                    ),
                  )),
                ],
              ),
            ),
          const SizedBox(height: 4),
          Expanded(
            child: _loading || (_pager.loading && _filtered.isEmpty)
                ? CxSkeletonCardList(
                    label: 'Loading tests',
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    gap: CxSpace.sm,
                    count: 10,
                    itemBuilder: (_, __) => const CxTestCardSkeleton(),
                  )
                : _currentTestsFailed || (_catalogFailed && _filtered.isEmpty)
                ? SingleChildScrollView(
                    child: CxErrorState(
                      title: 'Couldn\'t load tests',
                      message: 'Check your internet and try again.',
                      retryLabel: 'Retry',
                      onRetry: _currentTestsFailed ? _loadTests : _pager.refresh,
                    ),
                  )
                : _filtered.isEmpty
                    ? const CxEmptyState(
                        icon: Icons.search_off_rounded,
                        title: 'No tests found',
                      )
                    : NotificationListener<ScrollNotification>(
                      onNotification: (n) => !_catalogFailed && _pager.onScroll(n),
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                        // One extra row at the end while more pages exist:
                        // the next page's spinner, or "Show more". When the
                        // catalog didn't load: a message with Retry on top, or
                        // skeleton cards at the end while it is retried.
                        itemCount: _filtered.length + (_catalogFailed || _pager.hasMore ? 1 : 0),
                        itemBuilder: (_, index) {
                          var i = index;
                          if (_catalogFailed && !_pager.loading) {
                            if (i == 0) {
                              return Padding(
                                padding: const EdgeInsets.only(bottom: CxSpace.md),
                                child: CxRetryBanner(
                                  message: 'We couldn\'t load the other tests. Your selected tests are still here.',
                                  onRetry: _pager.refresh,
                                ),
                              );
                            }
                            i--;
                          }
                          if (i >= _filtered.length && _catalogFailed) {
                            return Semantics(
                              label: 'Loading more tests',
                              child: const Column(children: [
                                CxTestCardSkeleton(),
                                SizedBox(height: CxSpace.sm),
                                CxTestCardSkeleton(),
                                SizedBox(height: CxSpace.sm),
                                CxTestCardSkeleton(),
                              ]),
                            );
                          }
                          if (i >= _filtered.length) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Center(
                                child: _pager.loadingMore
                                    ? const SizedBox(width: 22, height: 22,
                                        child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen))
                                    : CxButton.secondary(
                                        onPressed: _pager.loadMore,
                                        icon: Icons.expand_more_rounded,
                                        compact: true,
                                        label: 'Show more (${_pager.total - _pager.items.length} more)',
                                      ),
                              ),
                            );
                          }
                          final t = _filtered[i];
                          final selected = _selectedTests.containsKey(t.id);
                          final isHome = widget.booking.mode == 'Home Collection';
                          final disabled = isHome ? !t.availableForHome : !t.availableForLab;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: CxSpace.sm),
                            child: Semantics(
                            button: true,
                            selected: selected,
                            child: Material(
                              color: disabled
                                  ? const Color(0xFFF5F5F5)
                                  : selected ? CxColors.brandSurface : Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: CxRadius.lgAll,
                                side: BorderSide(
                                  color: selected ? CxColors.brand : CxColors.border,
                                  width: selected ? 1.5 : 1,
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                            onTap: disabled ? null : () => setState(() {
                              if (selected) {
                                _selectedTests.remove(t.id);
                              } else {
                                _selectedTests[t.id] = t;
                              }
                              if (!_needsPrescription) _prescriptions.clear();
                            }),
                            child: Padding(
                              padding: const EdgeInsets.all(CxSpace.md),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Icon(
                                    selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                                    size: 22,
                                    color: disabled
                                        ? CxColors.textHint.withValues(alpha: 0.4)
                                        : selected ? AppColors.brandGreen : CxColors.textHint,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text.rich(TextSpan(children: [
                                          TextSpan(text: t.name, style: CxText.cardTitle),
                                          if (t.testCode != null) ...[
                                            const TextSpan(text: ' '),
                                            TextSpan(
                                              text: '(${t.testCode})',
                                              style: const TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w400,
                                                color: CxColors.textSecondary,
                                              ),
                                            ),
                                          ],
                                        ])),
                                        const SizedBox(height: 2),
                                        Row(children: [
                                          if (t.paramCount != null && t.paramCount! > 0) ...[
                                            GestureDetector(
                                              onTap: () => _showTestDetail(t, selected),
                                              child: Text(
                                                '${t.paramCount} parameter${t.paramCount! > 1 ? "s" : ""}',
                                                style: CxText.caption.copyWith(
                                                  color: CxColors.brand,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                            if (t.reportStatus.isNotEmpty)
                                              const Text(' | ', style: TextStyle(fontSize: 11, color: CxColors.textSecondary)),
                                          ],
                                          if (t.reportStatus.isNotEmpty)
                                            Text('Report within ${t.reportStatus}', style: CxText.caption),
                                        ]),
                                        if (disabled)
                                          Text(
                                            !t.availableForHome ? 'Lab visit only' : 'Home collection only',
                                            style: const TextStyle(fontSize: 11, color: CxColors.textHint, fontWeight: FontWeight.w500),
                                          ),
                                      ],
                                    ),
                                  ),
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text('₹${t.finalPrice.toInt()}',
                                          style: CxText.price.copyWith(fontSize: 15)),
                                      if (t.hasOffer) ...[
                                        Text('₹${t.originalPrice.toInt()}',
                                            style: const TextStyle(fontSize: 11, color: CxColors.textHint, decoration: TextDecoration.lineThrough)),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFE65100).withValues(alpha: 0.1),
                                            borderRadius: BorderRadius.circular(4),
                                          ),
                                          child: Text('${(t.offerPercent ?? 0).toInt()}% OFF',
                                              style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFFE65100))),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                              ),
                            ),
                            ),
                          );
                        },
                      ),
                    ),
          ),
          if (!_loading && _needsPrescription) _buildPrescriptionSection(),

          Container(
            padding: EdgeInsets.fromLTRB(
                CxSpace.gutter, CxSpace.md, CxSpace.gutter,
                (mq.viewInsets.bottom > 0 ? 0 : mq.padding.bottom) + CxSpace.lg),
            decoration: const BoxDecoration(
              color: AppColors.white,
              border: Border(top: BorderSide(color: CxColors.border)),
            ),
            child: CxButton(
                onPressed: _selectedIds.isEmpty || _saving ||
                    (_needsPrescription && _prescriptions.isEmpty)
                    ? null : _save,
                loading: _saving,
                label: _selectedIds.isEmpty
                            ? 'Select at least one test'
                            : (_needsPrescription && _prescriptions.isEmpty)
                                ? 'Upload prescription to continue'
                                : _diffAmount > 0.5 && _isPaid
                                    ? 'Pay ₹${_topUpAmount.toInt()} & Confirm'
                                    : _removalCausesRefund
                                        ? 'Confirm & Get ₹${_refundAmount.toInt()} Refund'
                                        : 'Update Booking · ₹${_total.toInt()}',
            ),
          ),
        ],
      ),
      ),
      ),
      ),
    );
  }
}

// ─── Prescription source picker tile ─────────────────────────────────────────

class _EditCategoryChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _EditCategoryChip({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? AppColors.brandGreen : Colors.white,
            borderRadius: CxRadius.pill,
            border: Border.all(color: selected ? AppColors.brandGreen : CxColors.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: selected ? Colors.white : CxColors.textSecondary,
            ),
          ),
        ),
      );
}

class _EditPresSourceTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _EditPresSourceTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  // Same look as the shared option card; tap behaviour unchanged.
  @override
  Widget build(BuildContext context) {
    return CxOptionCard(
      icon: icon,
      title: title,
      subtitle: subtitle,
      onTap: onTap,
    );
  }
}

// ─── Full-screen prescription image viewer ────────────────────────────────────

class _EditPresViewerPage extends StatefulWidget {
  final List<Uint8List> images;
  final int initialIndex;

  const _EditPresViewerPage({required this.images, required this.initialIndex});

  @override
  State<_EditPresViewerPage> createState() => _EditPresViewerPageState();
}

class _EditPresViewerPageState extends State<_EditPresViewerPage> {
  late final PageController _pageCtrl;
  late int _current;

  @override
  void initState() {
    super.initState();
    _current = widget.initialIndex;
    _pageCtrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('${_current + 1} / ${widget.images.length}',
            style: const TextStyle(fontSize: 14, color: Colors.white70)),
        centerTitle: true,
        elevation: 0,
      ),
      body: Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _pageCtrl,
              itemCount: widget.images.length,
              onPageChanged: (i) => setState(() => _current = i),
              itemBuilder: (_, i) => InteractiveViewer(
                minScale: 0.8,
                maxScale: 4.0,
                child: Center(
                  child: Image.memory(widget.images[i], fit: BoxFit.contain),
                ),
              ),
            ),
          ),
          if (widget.images.length > 1)
            Padding(
              padding: EdgeInsets.only(
                  bottom: MediaQuery.of(context).padding.bottom + 16, top: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(widget.images.length, (i) => AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: i == _current ? 18 : 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: i == _current ? AppColors.brandGreen : Colors.white38,
                    borderRadius: BorderRadius.circular(3),
                  ),
                )),
              ),
            ),
        ],
      ),
    );
  }
}
