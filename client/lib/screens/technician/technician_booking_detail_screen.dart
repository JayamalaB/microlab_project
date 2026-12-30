import 'dart:async';
import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/services/razorpay_service.dart';
import 'package:microlab/services/socket_service.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/services/package_pager.dart';
import 'package:microlab/models/technician_booking.dart';
import 'package:microlab/models.dart' show BranchModel, TestModel;
import '../customer/customer_dashboard_screen.dart' show TestDetailSheet;
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/utils/dob_age.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';
import 'package:microlab/widgets/tech/tech_branch_picker_sheet.dart';
import 'package:microlab/widgets/tech/tech_sample_checklist_sheet.dart';
import 'package:microlab/utils/booking_day.dart';
import 'technician_active_job_screen.dart';
// ₹ amount for display — whole rupees as "1229", and paise kept as
// "1229.50" (never cut off, so a due like ₹0.50 doesn't show as ₹0).
String _inr(num v) {
  final r = (v * 100).round() / 100;
  return r == r.truncateToDouble() ? r.toInt().toString() : r.toStringAsFixed(2);
}

// Popped by TechnicianBookingDetailScreen (see _exitScreen) when the
// technician leaves mid-journey from an instance that was itself opened from
// the live map/active-job screen. Every intermediate layer that pushed
// TechnicianActiveJobScreen or TechnicianBookingDetailScreen — in either
// file — must check for this exact value in its own `.then()` and, if seen,
// immediately pop itself with the same value rather than running its normal
// completion handling. That cascades the exit signal upward through however
// many layers actually exist, ending at the Dashboard's own top-level
// `.then()`, which doesn't recognise this value and simply treats it as "not
// completed" — stopping the cascade exactly where it should. A fixed
// "pop N times" shortcut can't work here because the real distance back to
// the Dashboard varies: TechnicianActiveJobScreen can be reached either
// directly from the Dashboard, or from inside Manage Booking itself.
const kExitToDashboard = 'exit_to_dashboard';

// Popped by Manage Booking after the technician moved the job to another of
// their times (they keep it): the Dashboard reloads its list.
const kRescheduled = 'rescheduled';

// A test picker whose list couldn't be loaded.
Widget _pickerError(PackagePager pager) => Padding(
      padding: const EdgeInsets.all(TechSpace.md),
      child: TechRetryBanner(message: "We couldn't load the test list.", onRetry: pager.refresh),
    );

// ─── Prescription doc model ──────────────────────────────────────────────────

class _TechPresDoc {
  final int? docId;         // null while uploading; set once saved to server
  final Uint8List? bytes;   // local bytes present only while uploading
  final String? url;        // remote URL set after upload completes
  final String fileName;
  final DateTime uploadedAt;
  bool isUploading;
  String docStatus;
  // Which patient this document belongs to — the booking's own primary
  // patient, or a family member's, when this visit has more than one.
  // Populated from ip_booking_documents.patient_id on fetch, or defaults to
  // the primary patient for docs the technician uploads from this screen.
  final int? patientId;
  // Who added it: 'customer', 'technician', or null when unknown (older rows).
  final String? uploadedBy;

  _TechPresDoc({
    this.docId,
    this.bytes,
    this.url,
    required this.fileName,
    required this.uploadedAt,
    this.isUploading = false,
    this.docStatus = 'pending_review',
    this.patientId,
    this.uploadedBy,
  });

  bool get isVerified => docStatus == 'verified';
  bool get byCustomer => uploadedBy == 'customer';
}

// (Test catalogue is now loaded from the server — see _loadItems)

// ─── Journey steps ────────────────────────────────────────────────────────────

// Parts of the sample-collection photo flow, shown on the photo box.
enum _ProofStep { camera, uploading, saving }

class _JourneyStep {
  final String status;
  final String label;
  final String description;
  final IconData icon;
  final Color color;
  const _JourneyStep({
    required this.status, required this.label,
    required this.description, required this.icon, required this.color,
  });
}

const List<_JourneyStep> _journeySteps = [
  _JourneyStep(
    status: 'Confirmed',
    label: 'Confirmed',
    description: 'Booking confirmed',
    icon: Icons.check_circle_outline,
    color: AppColors.brandGreen,
  ),
  _JourneyStep(
    status: 'Journey Started',
    label: 'Journey Started',
    description: 'On the way to customer',
    icon: Icons.directions_bike_rounded,
    color: Color(0xFF1565C0),
  ),
  _JourneyStep(
    status: 'Destination Reached',
    label: 'Destination Reached',
    description: 'Arrived at customer location',
    icon: Icons.location_on_rounded,
    color: Color(0xFF6A1B9A),
  ),
  _JourneyStep(
    status: 'Collection Started',
    label: 'Collection Started',
    description: 'Sample collection in progress',
    icon: Icons.science_outlined,
    color: Color(0xFFE65100),
  ),
  _JourneyStep(
    status: 'Sample Collected',
    label: 'Sample Collected',
    description: 'Sample successfully collected',
    icon: Icons.biotech_rounded,
    color: Color(0xFF6A1B9A),
  ),
  _JourneyStep(
    status: 'OTP Verified',
    label: 'OTP Verified',
    description: 'Identity verified by patient',
    icon: Icons.verified_user_outlined,
    color: Color(0xFF1565C0),
  ),
  _JourneyStep(
    status: 'Handed to Lab',
    label: 'Handed to Lab',
    description: 'Sample handed over to laboratory',
    icon: Icons.local_hospital_rounded,
    color: AppColors.brandGreen,
  ),
];

// ─── Screen ───────────────────────────────────────────────────────────────────

class TechnicianBookingDetailScreen extends StatefulWidget {
  final TechnicianBooking booking;
  final void Function(TechnicianBooking)? onNewBooking;
  // True when this screen was pushed on top of the live map/active-job
  // screen (technician_active_job_screen.dart) rather than directly from the
  // Dashboard. Lets the exit actions (back / Save Changes) skip past that
  // screen straight to the Dashboard when the technician leaves mid-journey
  // — but only then: reaching full completion (Handed to Lab) must still pop
  // just this screen, so the active-job screen's own completion choreography
  // (brief "handed over" status, haptic, delayed self-pop) keeps running.
  final bool cameFromActiveJob;
  const TechnicianBookingDetailScreen({
    super.key,
    required this.booking,
    this.onNewBooking,
    this.cameFromActiveJob = false,
  });

  @override
  State<TechnicianBookingDetailScreen> createState() =>
      _TechnicianBookingDetailScreenState();
}

class _TechnicianBookingDetailScreenState
    extends State<TechnicianBookingDetailScreen> with WidgetsBindingObserver {

  late String _currentStatus;
  List<Map<String, String>> _selectedTests = [];
  // IDs of tests that existed in the booking at screen open — used to block
  // deletion of paid original tests without affecting newly added ones.
  Set<String> _originalItemIds = {};
  bool get _itemsLoading => !_loaded.contains('items') && !_failed.contains('items');
  final PackagePager _techPager = PackagePager();
  List<({int id, String name})> _techCategories = [];
  bool _showAddTest = false;
  int? _selectedCategoryId;
  bool _techOffersOnly = false;
  final Map<String, Map<String, String>> _pendingTests = {};
  bool _addingTests = false;
  final stt.SpeechToText _speech = stt.SpeechToText();
  bool _speechAvailable = false;
  bool _isListening = false;
  final TextEditingController _addTestSearchCtrl = TextEditingController();

  // Hand Over to Lab — branch list for the "received branch/lab" picker,
  // fetched lazily (only when that dialog is actually about to open, not on
  // screen load) since it's only needed at the very end of the journey.
  List<BranchModel> _labBranches = [];

  // Document — multi-image upload
  final List<_TechPresDoc> _docUploads = [];
  bool _docIsPicking = false;
  // Which booking's photo is currently being captured/uploaded, if any —
  // only one camera capture can be in flight at a time. Keyed by BOOKING id,
  // not patient id: every patient on a visit has their own booking id and
  // it is always known, while the primary patient's patient id can be
  // missing (e.g. this screen opened from the live map). Comparing a null
  // patient id against "nothing capturing" (null == null) made that box
  // spin on "Opening camera…" forever with its tap disabled.
  int? _capturingProofBookingId;
  // Booking whose photo is being removed (✕ on the thumbnail), if any.
  int? _removingProofBookingId;
  // Which part of the capture is running — drives the box's label
  // ("Opening camera…" / "Uploading photo…" / "Saving photo…").
  _ProofStep _proofStep = _ProofStep.camera;
  // Bumped whenever a capture starts or is cancelled; a camera result or
  // upload that finishes for an older value is ignored.
  int _proofCaptureToken = 0;
  // Sample-collection proof photo — one per patient on this visit (primary +
  // family members), keyed by that patient's own booking_id (the photo is
  // stored per booking server-side, see ip_booking_documents). Never a
  // single shared value — otherwise the last patient photographed would
  // overwrite every other patient's display.
  final Map<int, String?> _proofUrlByBookingId = {};
  bool _collectionProofLoading = true;
  bool _docVerified  = false;
  bool _docsLoading  = true;
  final ScrollController _listCtrl = ScrollController();
  final GlobalKey _rxCardKey = GlobalKey();
  // Test/package prescriptions not yet verified (saved ones only).
  List<_TechPresDoc> get _unverifiedDocs =>
      _docUploads.where((d) => d.docId != null && !d.isVerified).toList();
  // Whether the PRIMARY patient's selected test/package requires a prescription.
  // Initialized from widget.booking.docRequired; recalculated once items load.
  late bool _docRequired;
  // Same requirement, tracked per patient on this visit (primary + family
  // members) — keyed by patient_id. Populated for the primary from the same
  // items load as _docRequired, and for each family member by fetching their
  // own booking's items (see _loadFamilyDocRequirements). A family member's
  // requirement is otherwise invisible: their tests live on a different
  // booking_id than this screen's own, so _docRequired alone never sees it.
  final Map<int, bool> _patientDocRequired = {};
  bool get _anyDocRequired => _patientDocRequired.values.any((v) => v);
  static const int _docMaxFiles = 5;
  final ImagePicker _picker = ImagePicker();

  // Payment — live values fetched from server in initState, overriding immutable widget.booking fields
  bool _isProcessingPayment = false;
  // Family visit with 2+ members still owing: how the customer chose to pay
  // — null (not asked yet), 'combined' (one payment for everyone) or
  // 'individual' (each member separately, in any order). See _startPayment.
  String? _familyPayMode;
  bool _isReloading = false;
  double _sessionPaymentCollected = 0.0;
  late String _livePaymentStatus;  // refreshed from server; starts from widget value
  late double _liveAmountPaid;     // refreshed from server; starts from widget value
  // Fixed at booking creation (tests + service charge at that time) — used to
  // back out the true service charge amount via _serviceCharge below.
  double _totalAmount = 0.0;
  // Additional charge the technician entered on site (amount + reason) —
  // already inside _totalAmount on the server, so it is backed out of
  // _serviceCharge and added back as its own line in _amountDue.
  double _additionalCharge = 0.0;
  String? _additionalChargeReason;
  bool _savingAdditionalCharge = false;
  // This booking's share of the technician's on-site discount — already
  // taken OFF _totalAmount on the server, so it is added back for
  // _serviceCharge and taken off again in _amountDue (its own bill line).
  double _discount = 0.0;
  String? _discountReason;
  bool _savingDiscount = false;
  // Charge packages on this visit, each {chargeId, bookingId, productId, name,
  // testCode, price, reason}, and the visit's service charge product name —
  // from _loadAdditionalCharges.
  List<Map<String, dynamic>> _chargePackages = [];
  String? _serviceChargeProductName;
  // Service charge collected on the spot (server: services/serviceCharge.js):
  // {status, productName, oneWayKm, roundTripKm, amount}. status null = booked
  // before this change (booking-time charge, shown as before); 'pending' /
  // 'calculated' = shown after arrival; 'applied' = in the bill;
  // 'no_product' = the technician adds a charge package.
  Map<String, dynamic>? _serviceChargeInfo;
  // Products for the "Add charge package" sheet, loaded on first use.
  List<Map<String, dynamic>> _chargeCatalogue = [];

  // Visit members linked to this booking (refreshed after each add)
  List<Map<String, dynamic>> _linkedPatients = [];
  // Each family member's own tests/packages + collection checklist state,
  // keyed by their own booking_id (never this screen's own booking_id) —
  // same Map<String,String> row shape as _selectedTests, populated by
  // _loadFamilyDocRequirements alongside its existing doc-required check.
  final Map<int, List<Map<String, String>>> _familyItems = {};
  // Tracks refund owed per family booking when a paid test is removed and
  // amount_due would go below zero — the overshoot is the refund amount.
  final Map<int, double> _familyPendingRefund = {};

  // OTP
  final List<TextEditingController> _otpControllers =
      List.generate(4, (_) => TextEditingController());
  final List<FocusNode> _otpFocusNodes =
      List.generate(4, (_) => FocusNode());
  bool _isVerifyingOtp  = false;
  bool _otpDialogOpen   = false;
  StreamSubscription<OtpVerifiedEvent>? _otpVerifiedSub;
  // Why nothing was paid, when the technician verifies the OTP without any
  // payment toward the visit — sent with the OTP and saved by the server like
  // a partial-payment reason.
  String? _noPaymentReason;
  bool _isResendingOtp  = false;
  bool _otpError        = false;
  String _otpErrorText  = 'Invalid OTP. Please try again.';

  // ── Loading ───────────────────────────────────────────────
  // Every section loads through _loadPart, under its own key: 'items',
  // 'bill', 'members', 'docs', 'charges', 'items<bookingId>' for a member's
  // tests and 'proof<bookingId>' for a photo.
  final Set<String> _loaded = {}; // has loaded at least once
  final Set<String> _failed = {}; // nothing loaded yet and the last try failed
  final Map<String, int> _startedLoads = {};
  final Map<String, int> _appliedLoads = {};
  // Saves of tests, documents and members still on their way to the server.
  int _writesRunning = 0;
  int _writesStarted = 0;
  Completer<void>? _writesIdle;
  Future<void> _memberLoads = Future.value(); // the members' tests and photos
  bool _refreshingPayment = false;

  // The figures of the bill are only right once all three are known.
  static const _billParts = ['items', 'bill', 'members'];
  bool get _billReady => _loaded.containsAll(_billParts);
  bool get _billFailed => !_billReady && _failed.any(_billParts.contains);

  /// Loads one section: [fetch] asks the server (and throws on failure),
  /// [apply] puts the reply on screen inside setState. Returns whether the
  /// section is up to date.
  ///  - A failure changes nothing on screen.
  ///  - A reply that is older than one already shown is dropped.
  ///  - A reply that may be older than a change made here meanwhile ([local]
  ///    describes what is on screen) is dropped and asked for again.
  Future<bool> _loadPart<T>(
    String key,
    Future<T> Function() fetch,
    void Function(T data) apply, {
    String Function()? local,
  }) async {
    final id = _startedLoads[key] = (_startedLoads[key] ?? 0) + 1;
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        while (_writesRunning > 0) {
          await (_writesIdle ??= Completer<void>()).future;
        }
        if (!mounted) return false;
        final writes = _writesStarted;
        final before = local?.call();
        final data = await fetch();
        if (!mounted) return false;
        if ((_appliedLoads[key] ?? 0) > id) return true;
        if (writes != _writesStarted || local?.call() != before) continue;
        setState(() {
          apply(data);
          _loaded.add(key);
          _failed.remove(key);
        });
        _appliedLoads[key] = id;
        return true;
      }
      throw const RefreshFailed('changed on screen while loading');
    } catch (e) {
      debugPrint('[_loadPart] $key ERROR: $e');
      if (mounted && !_loaded.contains(key)) setState(() => _failed.add(key));
      return false;
    }
  }

  /// Wraps a save, so that no reload is shown that the server answered before
  /// the save was done.
  Future<T> _saving<T>(Future<T> save) async {
    _writesStarted++;
    _writesRunning++;
    try {
      return await save;
    } finally {
      if (--_writesRunning == 0) {
        _writesIdle?.complete();
        _writesIdle = null;
      }
    }
  }

  /// Retry buttons: loads the sections of [keys] that failed.
  void _retry(List<String> keys) {
    final again = keys.where(_failed.contains).toList();
    setState(() {
      _failed.removeAll(again);
      if (again.contains('docs')) _docsLoading = true;
    });
    for (final key in again) {
      switch (key) {
        case 'items':   _loadItems();
        case 'bill':    _refreshPaymentInfo();
        case 'members': _loadLinkedPatients();
        case 'docs':    _loadDocs();
        case 'charges': _loadAdditionalCharges();
      }
    }
  }

  // ── Computed ──────────────────────────────────────────────

  double get _testsTotal =>
      _selectedTests.fold(0, (s, t) => s + (double.tryParse(t['price'] ?? '0') ?? 0));

  // Sum of only the tests that existed when the booking was first created —
  // used (not _testsTotal, which includes tests added later at the door) to
  // back out the true, stable service charge amount below.
  double get _originalItemsTotal => _selectedTests
      .where((t) => _originalItemIds.contains(t['id']))
      .fold(0.0, (s, t) => s + (double.tryParse(t['price'] ?? '0') ?? 0));

  // total_amount is fixed at booking creation (original tests + service
  // charge). Subtracting the original tests' total isolates the service
  // charge — stable regardless of tests added/removed after that point.
  double get _serviceCharge {
    final sc = _totalAmount + _discount - _originalItemsTotal - _additionalCharge;
    return sc < 0.0 ? 0.0 : sc;
  }

  double get _amountDue {
    final due = (_testsTotal + _serviceCharge + _additionalCharge - _discount) - (_liveAmountPaid + _sessionPaymentCollected);
    // Rounded to paise so float leftovers (e.g. 0.0000001) never count as due.
    final r = (due * 100).round() / 100;
    return r < 0.0 ? 0.0 : r;
  }

  // Additional charges can be entered on site — from Destination Reached up
  // to Sample Collected (same window the server allows). From OTP Verified
  // the visit is finalised.
  bool get _canEditAdditionalCharge => const [
        'Destination Reached', 'Collection Started', 'Sample Collected',
      ].contains(_currentStatus);

  bool get _paymentDone => _amountDue <= 0.0;

  // All patients on this visit — the booking's own primary patient plus any
  // family members added at booking time. Drives the per-patient prescription
  // grouping so each document renders only under its actual patient, and a
  // patient with none shows "No Prescription Uploaded" instead of another
  // member's upload.
  List<Map<String, dynamic>> get _visitPatients => [
        {
          'id':        widget.booking.patientId,
          'name':      widget.booking.customerName,
          'isPrimary': true,
          'bookingId': int.tryParse(widget.booking.id),
        },
        ..._linkedPatients.map((p) => {
              'id':        (p['patient_id'] as num?)?.toInt(),
              'name':      (p['patient_name'] as String? ?? 'Family Member').toUpperCase(),
              'isPrimary': false,
              'bookingId': (p['booking_id'] as num?)?.toInt(),
            }),
      ];

  // True once any payment — full or partial — has been recorded for this
  // visit. The completion gate only requires SOME payment to have been
  // collected, not the full amount: any remaining balance is settled later
  // (e.g. at report delivery), so it must not block finishing this visit.
  bool get _paymentInitiated =>
      _paymentDone || _liveAmountPaid > 0 || _sessionPaymentCollected > 0;

  // Gate for Enter OTP / Handed to Lab on a visit (single or family): open
  // once ANY payment has been recorded toward the visit — the main booking or
  // any family member, full or partial, in single or individual payment mode.
  // Remaining balances are collected later, the same rule as a single
  // booking. (Previously every family member had to have paid something,
  // so a partial single payment that only reached the main patient kept the
  // OTP step locked.)
  bool get _visitPaymentStarted =>
      _paymentInitiated ||
      _linkedPatients.any((c) {
        final status = c['payment_status'] as String?;
        return status == 'paid' || status == 'partial';
      });

  int get _currentStepIndex =>
      _journeySteps.indexWhere((s) => s.status == _currentStatus);

  bool get _isCompleted => _currentStatus == 'Handed to Lab';
  // Visit is finalized after OTP Verified — no more edits allowed from this point.
  bool get _isFinalized => _currentStatus == 'OTP Verified' || _currentStatus == 'Handed to Lab';
  bool get _canAdvance  => !_isCompleted;
  // Collection checklist becomes visible once the journey has reached
  // "Collection Started" — purely a display gate, does not affect whether
  // "Sample Collected" can be tapped (that stays independent of checklist state).
  bool get _showCollectionChecklist {
    final started = _journeySteps.indexWhere((s) => s.status == 'Collection Started');
    return started != -1 && _currentStepIndex >= started;
  }

  String? get _nextStatus {
    final idx = _currentStepIndex;
    if (idx < 0 || idx >= _journeySteps.length - 1) return null;
    return _journeySteps[idx + 1].status;
  }

  // The one action available right now — used by BOTH the button in the
  // Journey Status card and the bottom bar button, so the two always show
  // the same name and do the same thing. null when there is nothing to do.
  //   • Journey Started → Resume (reopens the live map)
  //   • otherwise       → the next step (OTP step reads "Enter OTP")
  //   • Handed to Lab   → no step left (the bottom button shows "Done")
  // Not started yet and booked for a later day: the journey can't start
  // until that day (the bottom button shows it dimmed, with the day).
  bool get _startLocked =>
      _nextStatus == 'Journey Started' && isAfterToday(widget.booking.date);

  ({String label, VoidCallback onTap})? get _currentAction {
    if (!_canAdvance) return null;
    if (_startLocked) return null;
    if (_currentStatus == 'Journey Started') {
      return (label: 'Resume Journey', onTap: _resumeJourney);
    }
    final idx = _currentStepIndex;
    if (_nextStatus == null || idx < 0) return null;
    final nextLabel = _journeySteps[idx + 1].label;
    return (
      label: nextLabel == 'OTP Verified' ? 'Enter OTP' : nextLabel,
      onTap: _advanceStatus,
    );
  }

  @override
  void initState() {
    super.initState();
    _currentStatus        = widget.booking.status;
    _livePaymentStatus    = widget.booking.paymentStatus;
    _liveAmountPaid       = widget.booking.amountPaid;
    _docRequired          = widget.booking.docRequired;
    if (widget.booking.patientId != null) {
      _patientDocRequired[widget.booking.patientId!] = _docRequired;
    }
    WidgetsBinding.instance.addObserver(this);
    // The admin portal can verify the collection OTP for the technician —
    // move this screen on (and close the OTP dialog) when that happens.
    _otpVerifiedSub = SocketService.instance.onOtpVerified.listen(_onOtpVerifiedElsewhere);
    _speech.initialize().then((ok) { if (mounted) setState(() => _speechAvailable = ok); });
    _loadItems();
    _loadDocs();
    _loadCollectionProof();
    _loadLinkedPatients();
    _refreshPaymentInfo();
    _loadAdditionalCharges();
    // A collection photo taken just before Android closed the app (see
    // _recoverLostProofPhoto) is uploaded now instead of being lost.
    _recoverLostProofPhoto();
  }

  // Coming back from the camera app. Normally the photo arrives right
  // away; if it hasn't a few seconds later, Android closed our screen while
  // the camera was open and the result went missing — recover it instead of
  // leaving "Opening camera…" spinning.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_capturingProofBookingId == null || _proofStep != _ProofStep.camera) return;
    final token = _proofCaptureToken;
    Future.delayed(const Duration(seconds: 5), () {
      if (!mounted || token != _proofCaptureToken) return;
      if (_capturingProofBookingId == null || _proofStep != _ProofStep.camera) return;
      debugPrint('[CollectionProof] no camera result 5s after resume — trying lost-data recovery');
      _recoverLostProofPhoto(fromResume: true);
    });
  }

  // Every booking on this visit that can carry an additional charge — this
  // screen's own booking plus family members with their own booking.
  List<({int bookingId, String name, double amount, String? reason, bool isMain})>
      get _additionalChargeTargets {
    final mainId = int.tryParse(widget.booking.id);
    return [
      if (mainId != null)
        (bookingId: mainId, name: widget.booking.customerName,
         amount: _additionalCharge, reason: _additionalChargeReason, isMain: true),
      for (final p in _linkedPatients)
        if ((p['booking_id'] as num?) != null)
          (bookingId: (p['booking_id'] as num).toInt(),
           name: p['patient_name'] as String? ?? 'Visit Member',
           amount: double.tryParse(p['additional_charge_amount']?.toString() ?? '') ?? 0.0,
           reason: p['additional_charge_reason'] as String?,
           isMain: false),
    ];
  }

  // Charge packages on this visit and the service charge product name, for
  // the Billing Summary and the charge cards.
  Future<bool> _loadAdditionalCharges() {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    return _loadPart('charges', () async {
      final data = await ApiService.getAdditionalCharges(bookingId);
      return data ?? (throw const RefreshFailed('charges'));
    }, (data) {
      _chargePackages           = (data['charges'] as List? ?? []).cast<Map<String, dynamic>>();
      _serviceChargeProductName = data['serviceChargeProductName'] as String?;
      _serviceChargeInfo        = data['serviceCharge'] as Map<String, dynamic>?;
    });
  }

  double _packagesTotalFor(int bookingId) => _chargePackages
      .where((c) => (c['bookingId'] as num?)?.toInt() == bookingId)
      .fold(0.0, (s, c) => s + ((c['price'] as num?)?.toDouble() ?? 0.0));

  // The part of a booking's additional charge typed in with an older app
  // version (amount + reason) — what is left after its charge packages.
  double _typedChargeFor(int bookingId, double additionalCharge) {
    final typed = ((additionalCharge - _packagesTotalFor(bookingId)) * 100).round() / 100;
    return typed > 0 ? typed : 0.0;
  }

  // New totals from an add/remove reply: this screen's own booking is
  // updated in place, a family member's by reloading the visit members.
  Future<void> _applyChargeResult(int bookingId, Map<String, dynamic> res) async {
    if (bookingId == int.tryParse(widget.booking.id)) {
      setState(() {
        _totalAmount       = double.tryParse(res['totalAmount']?.toString() ?? '') ?? _totalAmount;
        _additionalCharge  = double.tryParse(res['additionalChargeAmount']?.toString() ?? '') ?? _additionalCharge;
        _livePaymentStatus = res['paymentStatus'] as String? ?? _livePaymentStatus;
      });
    } else {
      await _loadLinkedPatients();
    }
    await _loadAdditionalCharges();
  }

  // "Add charge package": the technician picks one or more products (prices
  // set by the server) with an optional reason. Goes on the main patient's
  // booking, like the additional charge before it.
  Future<void> _addChargePackages() async {
    final mainId = int.tryParse(widget.booking.id);
    if (mainId == null) return;
    if (_chargeCatalogue.isEmpty) {
      setState(() => _savingAdditionalCharge = true);
      final packages = await ApiService.getChargePackages();
      if (!mounted) return;
      setState(() {
        _chargeCatalogue        = packages;
        _savingAdditionalCharge = false;
      });
      if (packages.isEmpty) {
        AppMessages.error(context, 'We couldn\'t load the packages. Please try again.');
        return;
      }
    }

    final choice = await showModalBottomSheet<({List<int> productIds, String reason})>(
      context: context,
      isScrollControlled: true,
      // The sheet draws its own rounded white surface (max 560px wide).
      backgroundColor: Colors.transparent,
      builder: (_) => _ChargePackageSheet(packages: _chargeCatalogue, patientName: widget.booking.customerName),
    );
    if (choice == null || !mounted) return;

    setState(() => _savingAdditionalCharge = true);
    final res = await ApiService.addAdditionalCharges(
      bookingId:  mainId,
      productIds: choice.productIds,
      reason:     choice.reason,
    );
    if (!mounted) return;
    setState(() => _savingAdditionalCharge = false);
    if (res['success'] != true) {
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t add the charge package. Please try again.'));
      // A package that went inactive meanwhile: fetch a fresh list next time.
      _chargeCatalogue = [];
      return;
    }
    await _applyChargeResult(mainId, res);
    if (!mounted) return;
    AppMessages.success(context, choice.productIds.length == 1
        ? 'Charge package added'
        : '${choice.productIds.length} charge packages added');
  }

  Future<bool> _confirmRemoveCharge(String name, double amount) {
    // Same result as before: true only when Remove is tapped.
    return showTechConfirm(
      context,
      icon: Icons.receipt_long_outlined,
      title: 'Remove charge?',
      message: '$name · ₹${_inr(amount)} will be taken off the bill.',
      confirmLabel: 'Remove',
      destructive: true,
    );
  }

  Future<void> _removeChargePackage(Map<String, dynamic> charge) async {
    final bookingId = (charge['bookingId'] as num?)?.toInt();
    final chargeId  = (charge['chargeId'] as num?)?.toInt();
    if (bookingId == null || chargeId == null) return;
    final name  = charge['name'] as String? ?? 'Charge package';
    final price = (charge['price'] as num?)?.toDouble() ?? 0.0;
    if (!await _confirmRemoveCharge(name, price) || !mounted) return;

    setState(() => _savingAdditionalCharge = true);
    final res = await ApiService.removeAdditionalCharge(bookingId: bookingId, chargeId: chargeId);
    if (!mounted) return;
    setState(() => _savingAdditionalCharge = false);
    if (res['success'] != true) {
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t remove the charge. Please try again.'));
      await _loadAdditionalCharges();
      return;
    }
    await _applyChargeResult(bookingId, res);
    if (!mounted) return;
    AppMessages.success(context, '$name removed');
  }

  // Removes a charge typed in with an older app version (amount 0 clears it).
  Future<void> _removeTypedCharge(int bookingId, double amount) async {
    if (!await _confirmRemoveCharge('Additional charge', amount) || !mounted) return;
    setState(() => _savingAdditionalCharge = true);
    final res = await ApiService.setAdditionalCharge(bookingId: bookingId, amount: 0, reason: '');
    if (!mounted) return;
    setState(() => _savingAdditionalCharge = false);
    if (res['success'] != true) {
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t remove the charge. Please try again.'));
      return;
    }
    if (bookingId == int.tryParse(widget.booking.id)) _additionalChargeReason = null;
    await _applyChargeResult(bookingId, res);
    if (!mounted) return;
    AppMessages.success(context, 'Additional charge removed');
  }

  // ── Discount (whole visit) ────────────────────────────────
  // One ₹ discount for the visit, given from Destination Reached up to
  // Sample Collected (same window as charges). The server takes it off the
  // bill and splits a family visit's discount by what each member owes.

  double _amountOf(Object? v) => double.tryParse(v?.toString() ?? '') ?? 0.0;

  // The visit's discount: this booking's share + each family member's.
  double get _visitDiscount => _linkedPatients.fold(
      _discount, (s, p) => s + _amountOf(p['technician_discount_amount']));

  String? get _visitDiscountReason {
    if ((_discountReason ?? '').isNotEmpty) return _discountReason;
    for (final p in _linkedPatients) {
      final r = p['technician_discount_reason'] as String?;
      if ((r ?? '').isNotEmpty) return r;
    }
    return null;
  }

  // What the visit owes now, and the most that can be given as a discount
  // (what it would owe without the current one).
  double get _visitDue => _linkedPatients.fold(
      _amountDue, (s, p) => s + _amountOf(p['amount_due']));
  double get _maxDiscount => ((_visitDue + _visitDiscount) * 100).round() / 100;

  // Shown after arrival, and only while something is (or was) due — a visit
  // fully paid at booking never shows it. Read-only from OTP Verified.
  bool get _showDiscountCard =>
      (_canEditAdditionalCharge || _isFinalized) && _maxDiscount > 0;

  Future<void> _openDiscountSheet() async {
    final mainId = int.tryParse(widget.booking.id);
    if (mainId == null) return;
    final choice = await showModalBottomSheet<({double amount, String reason})>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _DiscountSheet(
        maxAmount: _maxDiscount,
        current: _visitDiscount,
        currentReason: _visitDiscountReason,
        isFamily: _linkedPatients.any((p) => (p['booking_id'] as num?) != null),
      ),
    );
    if (choice == null || !mounted) return;

    setState(() => _savingDiscount = true);
    final res = await ApiService.applyDiscount(bookingId: mainId, amount: choice.amount, reason: choice.reason);
    if (!mounted) return;
    if (res['success'] != true) {
      setState(() => _savingDiscount = false);
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t apply the discount. Please try again.'));
      return;
    }
    await Future.wait([_refreshPaymentInfo(), _loadLinkedPatients()]);
    if (!mounted) return;
    setState(() => _savingDiscount = false);
    AppMessages.success(context, 'Discount of ₹${_inr(choice.amount)} applied');
  }

  Future<void> _removeDiscount() async {
    final mainId = int.tryParse(widget.booking.id);
    if (mainId == null) return;
    final ok = await showTechConfirm(
      context,
      icon: Icons.local_offer_outlined,
      title: 'Remove discount?',
      message: 'The discount of ₹${_inr(_visitDiscount)} will be taken off and the amount due goes back up.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (!ok || !mounted) return;

    setState(() => _savingDiscount = true);
    final res = await ApiService.removeDiscount(mainId);
    if (!mounted) return;
    if (res['success'] != true) {
      setState(() => _savingDiscount = false);
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t remove the discount. Please try again.'));
      return;
    }
    await Future.wait([_refreshPaymentInfo(), _loadLinkedPatients()]);
    if (!mounted) return;
    setState(() => _savingDiscount = false);
    AppMessages.success(context, 'Discount removed');
  }

  Widget _discountCard() {
    final editable = _canEditAdditionalCharge && !_savingDiscount;
    final given    = _visitDiscount > 0;
    if (!given) {
      // Nothing given yet: a single "Add discount" action (only while it can be).
      if (!_canEditAdditionalCharge) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: editable ? _openDiscountSheet : null,
          icon: _savingDiscount
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.local_offer_outlined, size: 18),
          label: const Text('Add discount', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          style: TextButton.styleFrom(
            foregroundColor: TechColors.brand,
            minimumSize: const Size(48, TechSize.minTouch),
          ),
        ),
      );
    }
    final reason = _visitDiscountReason;
    return Container(
      margin: const EdgeInsets.only(bottom: TechSpace.sm),
      padding: EdgeInsets.fromLTRB(TechSpace.md, 10, editable ? 4 : TechSpace.md, 10),
      decoration: const BoxDecoration(
        color: TechColors.successSurface,
        borderRadius: TechRadius.mdAll,
      ),
      child: Row(children: [
        const TechIconBadge(icon: Icons.local_offer_outlined, tone: TechTone.success, size: 32),
        const SizedBox(width: TechSpace.md),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Discount',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: TechColors.textPrimary)),
          if ((reason ?? '').isNotEmpty) Text(reason!, style: TechText.caption),
        ])),
        const SizedBox(width: TechSpace.sm),
        if (_savingDiscount)
          const Padding(
            padding: EdgeInsets.only(right: 12),
            child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        Text('− ₹${_inr(_visitDiscount)}',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TechColors.success)),
        if (editable) ...[
          IconButton(
            onPressed: _openDiscountSheet,
            icon: const Icon(Icons.edit_outlined, size: 19),
            color: TechColors.textSecondary,
            tooltip: 'Change discount',
          ),
          IconButton(
            onPressed: _removeDiscount,
            icon: const Icon(Icons.close_rounded, size: 20),
            color: TechColors.textSecondary,
            tooltip: 'Remove discount',
          ),
        ],
      ]),
    );
  }

  String _memberNameFor(int? bookingId) {
    if (bookingId == int.tryParse(widget.booking.id)) return widget.booking.customerName;
    final p = _linkedPatients.firstWhere(
        (p) => (p['booking_id'] as num?)?.toInt() == bookingId, orElse: () => const {});
    return (p['patient_name'] as String? ?? 'Visit Member').toUpperCase();
  }

  // The service charge line(s) of the Billing Summary. Collected on the spot:
  // shown with its package, km up & down and amount once it is in the bill
  // (after arrival); before that "After arrival"; no package for the km → ask
  // the technician to add one. Bookings from before this change: as before.
  List<Widget> _serviceChargeRows() {
    final info   = _serviceChargeInfo;
    final status = info?['status'] as String?;
    double? km(String key) => (info?[key] as num?)?.toDouble();

    if (status == null) {
      if (_serviceCharge <= 0) return const [];
      return [
        const SizedBox(height: 4),
        _BillRow(_serviceChargeProductName ?? 'Service Charge', '₹${_inr(_serviceCharge)}', sub: true),
      ];
    }
    if (status == 'applied') {
      final roundTrip = km('roundTripKm');
      final oneWay    = km('oneWayKm');
      return [
        const SizedBox(height: 4),
        _BillRow('Service Charge — ${info?['productName'] ?? 'Home Collection'}',
            '₹${_inr((info?['amount'] as num?)?.toDouble() ?? _serviceCharge)}', sub: true),
        if (roundTrip != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${roundTrip.toStringAsFixed(2)} km up & down'
                '${oneWay != null ? ' (${oneWay.toStringAsFixed(2)} km × 2)' : ''}',
                style: const TextStyle(fontSize: 11, color: AppColors.textHint),
              ),
            ),
          ),
      ];
    }
    final arrived = _canEditAdditionalCharge || _isFinalized;
    if (status == 'no_product' && arrived) {
      final roundTrip = km('roundTripKm');
      return [
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: const Color(0xFFFFF8E1),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFFFE082)),
          ),
          child: Text(
            'No service charge package for '
            '${roundTrip != null ? '${roundTrip.toStringAsFixed(2)} km up & down' : 'this distance'}. '
            'Please add one with "Add charge package".',
            style: const TextStyle(fontSize: 12, color: Color(0xFFE65100)),
          ),
        ),
      ];
    }
    return const [
      SizedBox(height: 4),
      _BillRow('Service Charge', 'After arrival', sub: true),
    ];
  }

  // Whole-visit bill, like the customer's checkout Billing Summary: each
  // patient's tests, the service charge (by its package name), every charge
  // added on site, then total, paid and due. Uses the same figures as the
  // payment buttons (_testsTotal, _serviceCharge, _amountDue and each family
  // booking's own total / amount due), so the two always agree.
  Widget _billingSummaryCard() {
    final members = _linkedPatients.where((p) => (p['booking_id'] as num?) != null).toList();
    double amountOf(Object? v) => double.tryParse(v?.toString() ?? '') ?? 0.0;

    final mainTotal = _testsTotal + _serviceCharge + _additionalCharge - _discount;
    final mainPaid  = _liveAmountPaid + _sessionPaymentCollected;
    var grandTotal  = mainTotal;
    var totalDue    = _amountDue;
    var paid        = mainPaid > mainTotal ? mainTotal : mainPaid;
    for (final m in members) {
      final total = amountOf(m['total_amount']);
      final due   = amountOf(m['amount_due']);
      grandTotal += total;
      totalDue   += due;
      paid       += (total - due) > 0 ? total - due : 0.0;
    }
    final typed = _additionalChargeTargets
        .map((t) => (name: t.name, amount: _typedChargeFor(t.bookingId, t.amount)))
        .where((t) => t.amount > 0)
        .toList();
    final showMember = members.isNotEmpty;

    // Not before every figure is known: a part would look like the total.
    if (!_billReady) {
      return _SectionCard(
        title: 'Billing Summary',
        icon: Icons.calculate_outlined,
        child: _billFailed
            ? TechRetryBanner(
                message: "We couldn't load the bill. Check the amount before collecting a payment.",
                onRetry: () => _retry(_billParts),
              )
            : const TechBillSkeleton(),
      );
    }

    return _SectionCard(
      title: 'Billing Summary',
      icon: Icons.calculate_outlined,
      child: Column(children: [
        if (_failed.contains('charges')) ...[
          TechRetryBanner(
            message: "We couldn't load the charge details. The total is right, but charges may be missing from the list.",
            onRetry: () => _retry(const ['charges']),
          ),
          const SizedBox(height: TechSpace.md),
        ],
        _BillRow('${widget.booking.customerName} (Tests)', '₹${_inr(_testsTotal)}'),
        for (final m in members) ...[
          const SizedBox(height: 4),
          _BillRow('${(m['patient_name'] as String? ?? 'Visit Member').toUpperCase()} (Tests)',
              // total_amount is after the discount — the tests' own price is shown.
              '₹${_inr(amountOf(m['total_amount']) - amountOf(m['additional_charge_amount'])
                  + amountOf(m['technician_discount_amount']))}'),
        ],
        ..._serviceChargeRows(),
        for (final c in _chargePackages) ...[
          const SizedBox(height: 4),
          _BillRow(
            '+ ${c['name'] ?? 'Charge package'}'
                '${showMember ? ' · ${_memberNameFor((c['bookingId'] as num?)?.toInt())}' : ''}',
            '₹${_inr((c['price'] as num?)?.toDouble() ?? 0.0)}',
            sub: true,
          ),
        ],
        for (final t in typed) ...[
          const SizedBox(height: 4),
          _BillRow('+ Additional charge${showMember ? ' · ${t.name}' : ''}', '₹${_inr(t.amount)}', sub: true),
        ],
        if (_visitDiscount > 0) ...[
          const SizedBox(height: 4),
          _BillRow('− Discount', '− ₹${_inr(_visitDiscount)}', sub: true),
        ],
        const Divider(height: 24),
        _BillRow('Grand Total', '₹${_inr(grandTotal)}', bold: true),
        if (paid > 0) ...[
          const SizedBox(height: 6),
          _BillRow('Paid', '₹${_inr(paid)}', sub: true),
        ],
        const SizedBox(height: TechSpace.md),
        // The figure the technician acts on, set apart.
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: const BoxDecoration(
            color: TechColors.brandSurface,
            borderRadius: TechRadius.mdAll,
          ),
          child: _BillRow(totalDue > 0 ? 'Amount Due' : 'Fully Paid', '₹${_inr(totalDue)}', bold: true, green: true),
        ),
      ]),
    );
  }

  // Fetches fresh payment_status + amount_paid from the server so the screen
  // never shows stale data from the time the dashboard last loaded bookings.
  Future<bool> _refreshPaymentInfo() {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    return _loadPart('bill', () async {
      final data = await ApiService.getBookingPaymentInfo(bookingId);
      return data ?? (throw const RefreshFailed('payment info'));
    }, (data) {
      _livePaymentStatus      = data['payment_status'] as String? ?? _livePaymentStatus;
      _liveAmountPaid         = double.tryParse(data['amount_paid']?.toString() ?? '') ?? _liveAmountPaid;
      _totalAmount            = double.tryParse(data['total_amount']?.toString() ?? '') ?? _totalAmount;
      _additionalCharge       = double.tryParse(data['additional_charge_amount']?.toString() ?? '') ?? 0.0;
      _additionalChargeReason = data['additional_charge_reason'] as String?;
      _discount               = double.tryParse(data['technician_discount_amount']?.toString() ?? '') ?? 0.0;
      _discountReason         = data['technician_discount_reason'] as String?;
      // Server value now includes everything paid — session tracking is redundant
      _sessionPaymentCollected = 0.0;
    },
        // A payment collected (or a test removed) while the request ran.
        local: () => '$_sessionPaymentCollected|$_liveAmountPaid|$_livePaymentStatus|$_totalAmount|$_additionalCharge|$_discount');
  }

  // "Refresh payment status": says how it went.
  Future<void> _refreshPaymentStatus() async {
    if (_refreshingPayment) return;
    setState(() => _refreshingPayment = true);
    final ok = await Future.wait([_refreshPaymentInfo(), _loadLinkedPatients()]);
    if (!mounted) return;
    setState(() => _refreshingPayment = false);
    ok.every((x) => x)
        ? AppMessages.success(context, 'Payment status updated', duration: const Duration(seconds: 2))
        : AppMessages.error(context, KeepDataRefresh.failMessage);
  }

  // Header row 2: "Booking No. 10000122 · Ref No. 182154" across the full width,
  // under the title. Booking No. = booking_ref (our booking number, used by the
  // admin panel); Ref No. = reference_no (the lab system's bill number, set
  // once the booking has synced). Shows whichever exist; no row when neither.
  // Labels light, numbers bold. A very large phone font shrinks the line
  // instead of cutting it.
  PreferredSizeWidget? _bookingNumbersBar() {
    final adminNo = widget.booking.bookingRef?.trim() ?? '';
    final refNo   = widget.booking.referenceNo?.trim() ?? '';
    if (adminNo.isEmpty && refNo.isEmpty) return null;
    final label = TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 12);
    const number = TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700);
    return PreferredSize(
      preferredSize: const Size.fromHeight(24),
      child: Padding(
        // Lined up with the title (after the back arrow).
        padding: const EdgeInsets.fromLTRB(56, 0, 16, 8),
        child: Align(
          alignment: Alignment.centerLeft,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text.rich(
              TextSpan(children: [
                if (adminNo.isNotEmpty) ...[
                  TextSpan(text: 'Booking No. ', style: label),
                  TextSpan(text: adminNo, style: number),
                ],
                if (adminNo.isNotEmpty && refNo.isNotEmpty) TextSpan(text: '  ·  ', style: label),
                if (refNo.isNotEmpty) ...[
                  TextSpan(text: 'Ref No. ', style: label),
                  TextSpan(text: refNo, style: number),
                ],
              ]),
              maxLines: 1,
            ),
          ),
        ),
      ),
    );
  }

  // Maps the server's collection_status value to the journey step label used
  // by _journeySteps / _currentStatus.
  // Returns null for a value it doesn't know, so the caller keeps the step
  // it has (a refresh never moves the journey back to Confirmed).
  static String? _mapCollectionStatus(String? cs) {
    switch (cs) {
      case 'assigned':          return 'Confirmed';
      case 'en_route':          return 'Journey Started';
      case 'arrived':           return 'Destination Reached';
      case 'collection_started':return 'Collection Started';
      case 'sample_collected':
      case 'collected':         return 'Sample Collected'; // older value
      case 'otp_verified':      return 'OTP Verified';
      case 'handed_to_lab':
      case 'handed_to_lab_pending':
      case 'completed':
      case 'all_collected':     return 'Handed to Lab';
      default:                  return null;
    }
  }

  // Pull and the refresh icon. What is on screen stays until the new data is
  // there; a section that can't be reloaded keeps what it has.
  Future<void> _reloadBookingData() async {
    if (_isReloading) return;
    setState(() => _isReloading = true);
    var ok = false;
    try {
      final results = await Future.wait([
        _loadDocs(),
        _refreshPaymentInfo(),
        _loadLinkedPatients(),
        _loadItems(),
        _loadAdditionalCharges(),
        _loadCollectionProof(),
        _reloadStatus(),
      ]);
      await _memberLoads;
      ok = results.every((x) => x);
    } finally {
      if (mounted) setState(() => _isReloading = false);
    }
    if (!mounted) return;
    ok
        ? AppMessages.success(context, 'Booking details refreshed', duration: const Duration(seconds: 2))
        : AppMessages.error(context, KeepDataRefresh.failMessage);
  }

  // Fetch live journey status from DB. A step taken here while the request
  // ran is newer than the reply, so it stays.
  Future<bool> _reloadStatus() async {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    if (bookingId == 0) return false;
    final before = _currentStatus;
    final data = await ApiService.fetchBookingStatus(bookingId);
    if (!mounted || data == null) return false;
    final mapped = _mapCollectionStatus(data['collection_status'] as String?);
    if (mapped != null && _currentStatus == before) setState(() => _currentStatus = mapped);
    return true;
  }

  // The saved documents replace those on screen; uploads still in progress
  // keep their placeholder. (_docsLoading is set by a caller that cleared
  // the list, so a failure then has nothing to show.)
  Future<bool> _loadDocs() async {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    if (_docsLoading) _loaded.remove('docs');
    final ok = await _loadPart('docs', () => ApiService.getPrescriptionsOrThrow(bookingId), (docs) {
      final shown = {for (final d in _docUploads) if (d.docId != null) d.docId: d};
      final uploading = _docUploads.where((d) => d.docId == null).toList();
      _docUploads
        ..clear()
        ..addAll(docs.map((d) {
          final docId  = (d['doc_id'] as num?)?.toInt();
          final status = d['doc_status'] as String? ?? 'pending_review';
          // The same object, for a verify that is still going through them.
          final same = shown[docId];
          if (same != null) return same..docStatus = status;
          return _TechPresDoc(
            docId:      docId,
            url:        d['file_path'] as String?,
            fileName:   d['file_name'] as String? ?? 'document',
            uploadedAt: DateTime.tryParse(d['created_at']?.toString() ?? '') ?? DateTime.now(),
            docStatus:  status,
            patientId:  (d['patient_id'] as num?)?.toInt(),
            uploadedBy: d['uploaded_by_role'] as String?,
          );
        }))
        ..addAll(uploading);
      _docVerified = _docUploads.isNotEmpty && _docUploads.every((d) => d.isVerified);
    }, local: () => _docUploads.map((d) => '${d.docId}:${d.docStatus}').join('|'));
    if (mounted && _docsLoading) setState(() => _docsLoading = false);
    return ok;
  }

  // Brings the Prescription card into view. The list builds lazily, so the
  // card may not exist yet — step down the list until it does.
  Future<void> _scrollToPrescriptions() async {
    for (var i = 0; i < 8 && _rxCardKey.currentContext == null; i++) {
      if (!_listCtrl.hasClients) return;
      final pos = _listCtrl.position;
      if (pos.pixels >= pos.maxScrollExtent) break;
      _listCtrl.jumpTo((pos.pixels + pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
      await WidgetsBinding.instance.endOfFrame;
    }
    final ctx = _rxCardKey.currentContext;
    if (ctx != null && ctx.mounted) {
      await Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 350), alignment: 0.05);
    }
  }

  Future<bool> _loadCollectionProof() async {
    final ok = await _loadProof(int.tryParse(widget.booking.id) ?? 0);
    if (mounted && _collectionProofLoading) setState(() => _collectionProofLoading = false);
    return ok;
  }

  // The photo of one patient, under their own booking id. Family members have
  // their own bookings — otherwise every patient would show whichever photo
  // happened to load last. A photo being taken or removed is left alone.
  Future<bool> _loadProof(int bookingId) async {
    if (_capturingProofBookingId == bookingId || _removingProofBookingId == bookingId) return true;
    return _loadPart('proof$bookingId', () => ApiService.getCollectionProofPhotoOrThrow(bookingId),
        (doc) => _proofUrlByBookingId[bookingId] = doc?['file_path'] as String?,
        local: () => '${_proofUrlByBookingId[bookingId]}|$_proofCaptureToken|$_removingProofBookingId');
  }

  // One booking's tests as the rows this screen shows.
  static List<Map<String, String>> _itemRows(List<Map<String, dynamic>> items) => items.map((i) => {
        'bookingItemId': i['booking_item_id']?.toString() ?? '',
        'id':            i['product_id']?.toString() ?? '',
        'name':          i['name']?.toString()     ?? '',
        'category':      i['category']?.toString() ?? 'General',
        // MySQL DECIMAL comes back as a String from mysql2 — parse it safely
        'price':         double.tryParse(i['price']?.toString() ?? '0')?.toStringAsFixed(0) ?? '0',
        // Per-item collection checklist state (item_status: 'collected' /
        // 'pending'; see _itemState).
        'collected':     _itemState(i['item_status']),
        'pendingReason': i['pending_reason']?.toString() ?? '',
        'offer':         i['offer']?.toString() ?? 'no',
        'original_price': double.tryParse(i['original_price']?.toString() ?? '0')?.toStringAsFixed(0) ?? '0',
        'offer_pct':     double.tryParse(i['offer_pct']?.toString() ?? '0')?.toStringAsFixed(0) ?? '0',
      }).toList();

  static bool _needsDoc(List<Map<String, dynamic>> items) => items.any((i) {
        final v = i['doc_required'];
        return v == 1 || v == true || v == '1' || v == 'yes';
      });

  Future<bool> _loadItems() async {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    _loadCategories();
    final ok = await _loadPart('items', () => ApiService.getBookingItemsOrThrow(bookingId), (items) {
      _selectedTests = _itemRows(items);
      _originalItemIds = items.map((i) => i['product_id']?.toString() ?? '').toSet();
      // Recalculate from actual items — covers tests added/removed during
      // the visit. Scoped to this booking's own items only; family
      // members' own requirements are tracked separately (see
      // _loadFamilyDocRequirements) since their tests live on their own
      // booking_id, not this one.
      _docRequired = _needsDoc(items);
      if (widget.booking.patientId != null) {
        _patientDocRequired[widget.booking.patientId!] = _docRequired;
      }
    }, local: () => '$_selectedTests$_originalItemIds');
    // The add-test catalogue; more pages load on demand.
    if (mounted) _techPager.refresh();
    return ok;
  }

  // Filter chips of the add-test picker. Without them the picker still works.
  Future<void> _loadCategories() async {
    try {
      final categories = await ApiService.getPackageCategoriesOrThrow();
      if (mounted) setState(() => _techCategories = categories);
    } catch (e) {
      debugPrint('[_loadCategories] ERROR: $e');
    }
  }

  Future<bool> _loadLinkedPatients() {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    return _loadPart('members', () => ApiService.getLinkedPatientsOrThrow(bookingId), (patients) {
      _linkedPatients = patients;
      _memberLoads = Future.wait([
        _loadFamilyDocRequirements(patients),
        for (final p in patients)
          if ((p['booking_id'] as num?) != null) _loadProof((p['booking_id'] as num).toInt()),
      ]);
    }, local: () => '$_linkedPatients');
  }

  // Each family member's tests live on their OWN booking_id, never this
  // screen's own — so their prescription requirement is otherwise invisible
  // to _docRequired/_patientDocRequired. Fetches each member's own items
  // (same endpoint _loadItems already uses for the primary) to find out.
  Future<void> _loadFamilyDocRequirements(List<Map<String, dynamic>> patients) async {
    await Future.wait([
      for (final p in patients)
        if (p['patient_id'] != null && p['booking_id'] != null) _loadMemberItems(p),
    ]);
  }

  Future<bool> _loadMemberItems(Map<String, dynamic> member) {
    final pid = (member['patient_id'] as num).toInt();
    final bid = (member['booking_id'] as num).toInt();
    return _loadPart('items$bid', () => ApiService.getBookingItemsOrThrow(bid), (items) {
      _patientDocRequired[pid] = _needsDoc(items);
      _familyItems[bid] = _itemRows(items);
    }, local: () => '${_familyItems[bid]}');
  }

  Future<void> _openAddVisitMemberSheet() async {
    // Block adding family members once OTP has been verified — visit is finalized.
    if (_isFinalized) return;
    final parentBookingId = int.tryParse(widget.booking.id) ?? 0;
    if (parentBookingId == 0) return;
    final result = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddVisitMemberSheet(
        parentBookingId: parentBookingId,
        customerName: widget.booking.customerName,
        customerMobile: widget.booking.customerPhone,
        parentTestIds: _originalItemIds,
        linkedPatientIds: _linkedPatients
            .map((p) => (p['patient_id'] as num?)?.toInt() ?? 0)
            .where((id) => id > 0)
            .toSet(),
      ),
    );
    if (result != null && mounted) {
      final count     = result['count'] as int? ?? 1;
      final firstName = result['firstName'] as String? ?? '';
      // Reload items, payment info, and linked patients so all sections are fresh
      _loadItems();
      _refreshPaymentInfo();
      _loadLinkedPatients();
      // Prescriptions attached in the sheet: reload the list so they show in
      // the Prescription section right away.
      final presUploaded = result['presUploaded'] as int? ?? 0;
      final presFailed   = result['presFailed']   as int? ?? 0;
      if (presUploaded > 0) _loadDocs();
      if (mounted) {
        if (presFailed > 0) {
          AppMessages.warning(context,
              'Member added, but $presFailed prescription image${presFailed == 1 ? '' : 's'} '
              'didn\'t upload — add ${presFailed == 1 ? 'it' : 'them'} from the Prescription section.',
              duration: const Duration(seconds: 6));
        } else {
          final msg = count > 1
              ? '$count members added — collect payment below'
              : '$firstName added — collect payment below';
          AppMessages.success(context, msg, duration: const Duration(seconds: 4));
        }
      }
    }
  }

  @override
  void dispose() {
    _otpVerifiedSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    clearRazorpay();
    for (final c in _otpControllers) c.dispose();
    for (final f in _otpFocusNodes) f.dispose();
    _techPager.dispose();
    _listCtrl.dispose();
    super.dispose();
  }

  // ── Exit ────────────────────────────────────────────────────
  // Shared by the back arrow, the system back gesture, and the bottom
  // Save Changes/Done button — all three must behave identically.
  void _exitScreen() {
    // Full completion (Handed to Lab) always pops with `true` — every layer
    // above (map screen, any earlier Manage Booking instance) already reacts
    // to `true` with its own completion choreography, so this alone already
    // cascades correctly today; nothing else to signal.
    if (_isCompleted) {
      Navigator.of(context).pop(true);
      return;
    }
    // Entered directly from the Dashboard — a single plain pop already lands
    // there, no cascade needed.
    if (!widget.cameFromActiveJob) {
      Navigator.of(context).pop(null);
      return;
    }
    // Leaving mid-journey via a screen that was itself opened from the live
    // map/active-job screen. The real distance back to the Dashboard isn't
    // fixed — that screen can itself have been opened from another Manage
    // Booking instance — so instead of guessing a pop count, signal every
    // layer above to cascade the same exit upward (see kExitToDashboard).
    Navigator.of(context).pop(kExitToDashboard);
  }

  // ── Journey advance ───────────────────────────────────────

void _advanceStatus() {
  if (_currentStatus == 'Handed to Lab') return;
  if (_startLocked) return;

  final next = _nextStatus;
  if (next == null) return;

  // OTP step: some payment (full or partial) must be recorded toward the
  // visit first — see _visitPaymentStarted. A remaining balance doesn't
  // block this, only a complete absence of payment does.
  if (next == 'OTP Verified') {
    if (!_visitPaymentStarted) {
      _showCompleteSheet();
    } else {
      _showOtpDialog();
    }
    return;
  }

  // Final step: confirm, then emit handed_to_lab. No payment check here —
  // the OTP step before it already required a payment or a no-payment reason.
  if (next == 'Handed to Lab') {
    _showHandOverToLabDialog();
    return;
  }

  // Prescription gate: mandatory for EVERY patient on the visit whose test
  // requires one — not just the primary patient. Marking Sample Collected
  // cascades to every family member's booking at once server-side, so this
  // is the last point where a missing family-member prescription can still
  // be caught before that happens.
  if (next == 'Sample Collected' && _anyDocRequired) {
    final missing = _visitPatients.where((p) {
      final pid = p['id'] as int?;
      if (pid == null || _patientDocRequired[pid] != true) return false;
      return !_docUploads.any((d) => d.patientId == pid);
    }).toList();
    if (missing.isNotEmpty) {
      final names = missing.map((p) => p['name'] as String).join(', ');
      AppMessages.error(context, 'Upload prescription for: $names');
      return;
    }
    // Verifying happens in the Sample Collected checklist below.
  }

  // Sample Collected: every test on the visit must be marked collected, or
  // left pending with a reason, before the step is allowed.
  if (next == 'Sample Collected') {
    _confirmSampleChecklist();
    return;
  }

  final step = _journeySteps.firstWhere((s) => s.status == next);
  showDialog(
    context: context,
    builder: (_) => TechDialog(
      icon: step.icon,
      title: '$next?',
      message: step.description,
      actions: [
        TechButton.secondary(
          label: 'Cancel', compact: true,
          onPressed: () => Navigator.pop(context),
        ),
        TechButton(
          label: 'Confirm', compact: true,
          onPressed: () {
            Navigator.pop(context);
            _handleStatusTransition(next);
          },
        ),
      ],
    ),
  );
}

// ── Sample Collected checklist ─────────────────────────────
// Lists every saved test on the visit (this patient + family members). The
// technician marks each Collected or Pending; a pending test needs a reason.
// On Confirm the changes are saved per test (item_status / pending_reason),
// then Sample Collected is sent and the server checks the tests again.
bool _sampleSubmitting = false;

Future<void> _confirmSampleChecklist() async {
  if (_sampleSubmitting) return;
  final bookingId = int.tryParse(widget.booking.id) ?? 0;

  SampleChecklistItem? toItem(int bid, Map<String, String> t) {
    final itemId = int.tryParse(t['bookingItemId'] ?? '');
    if (itemId == null || itemId <= 0) return null; // not saved on the booking yet
    return SampleChecklistItem(
      bookingId: bid,
      bookingItemId: itemId,
      name: (t['name'] ?? '').isEmpty ? 'Test' : t['name']!,
      collected: t['collected'] == 'collected',
      reason: t['pendingReason'] ?? '',
    );
  }

  final groups = <SampleChecklistGroup>[
    SampleChecklistGroup(
      patientName: widget.booking.customerName,
      items: _selectedTests.map((t) => toItem(bookingId, t)).whereType<SampleChecklistItem>().toList(),
    ),
    for (final p in _linkedPatients)
      if ((p['booking_id'] as num?) != null)
        SampleChecklistGroup(
          patientName: (p['patient_name'] as String? ?? 'Family Member').toUpperCase(),
          items: (_familyItems[(p['booking_id'] as num).toInt()] ?? const <Map<String, String>>[])
              .map((t) => toItem((p['booking_id'] as num).toInt(), t))
              .whereType<SampleChecklistItem>()
              .toList(),
        ),
  ].where((g) => g.items.isNotEmpty).toList();

  if (groups.isEmpty) {
    AppMessages.warning(context, 'Add the tests for this visit before marking Sample Collected.');
    return;
  }

  // Prescriptions shown above the tests: each patient's doctor prescription
  // still to verify (must be ticked).
  final rxDocs = <String, List<_TechPresDoc>>{};
  for (final d in _unverifiedDocs) {
    rxDocs.putIfAbsent('docs:${d.patientId}', () => []).add(d);
  }
  String nameOf(int? pid) =>
      (_visitPatients.firstWhere((v) => v['id'] == pid, orElse: () => const {})['name'] as String?) ??
      widget.booking.customerName;
  final rxItems = <SampleChecklistPrescription>[
    for (final e in rxDocs.entries)
      SampleChecklistPrescription(
        id: e.key,
        patientName: nameOf(e.value.first.patientId),
        label: 'Doctor prescription',
        imageUrls: e.value.map((d) => d.url).whereType<String>().toList(),
        required: true,
      ),
  ];

  // A tick in the sheet saves at once, so Manage Booking shows it verified
  // even if the sheet is then closed.
  Future<bool> saveRx(SampleChecklistPrescription rx) async {
    final docs = rxDocs[rx.id];
    if (docs == null) return false;
    return _markDocsVerified(only: docs);
  }

  final result = await showSampleChecklistSheet(
      context: context, groups: groups, prescriptions: rxItems, onPrescriptionCheck: saveRx);
  if (result == null || !mounted) return;

  setState(() => _sampleSubmitting = true);
  try {
    // Save what changed, test by test.
    final before = {for (final g in groups) for (final i in g.items) i.bookingItemId: i};
    for (final i in result) {
      final was = before[i.bookingItemId];
      final reason = i.collected ? '' : i.reason.trim();
      if (was != null && was.collected == i.collected && was.reason.trim() == reason) continue;
      final ok = await ApiService.setBookingItemCollected(
        bookingId: i.bookingId,
        bookingItemId: i.bookingItemId,
        collected: i.collected,
        reason: i.collected ? null : reason,
      );
      if (!mounted) return;
      if (!ok) {
        AppMessages.error(context, 'Couldn\'t save "${i.name}" — please try again.');
        return;
      }
      // Keep the on-screen checklist in step.
      final list = i.bookingId == bookingId ? _selectedTests : _familyItems[i.bookingId];
      final row = list?.firstWhere((t) => t['bookingItemId'] == '${i.bookingItemId}', orElse: () => {});
      if (row != null && row.isNotEmpty) {
        setState(() {
          row['collected'] = i.collected ? 'collected' : 'pending';
          row['pendingReason'] = reason;
        });
      }
    }

    final ack = await SocketService.instance.emitSampleCollectedChecked(bookingId: bookingId);
    if (!mounted) return;
    if (ack['success'] == true) {
      setState(() => _currentStatus = 'Sample Collected');
      final pending = result.where((i) => !i.collected).length;
      AppMessages.success(context, pending == 0
          ? 'Sample collected'
          : 'Sample collected — $pending ${pending == 1 ? 'test' : 'tests'} left pending with a reason');
    } else {
      // The server found a prescription still unverified (e.g. verified on
      // another phone, or added meanwhile) — reload so the screen shows it.
      if (ack['code'] == 'PRESCRIPTION_UNVERIFIED' && !_docUploads.any((d) => d.docId == null)) {
        setState(() {
          _docUploads.clear();
          _docsLoading = true;
        });
        _loadDocs();
      }
      AppMessages.error(context, AppMessages.serverMessage(ack['message'],
          fallback: 'We couldn\'t record Sample Collected. Please try again.'));
    }
  } finally {
    if (mounted) setState(() => _sampleSubmitting = false);
  }
}

  // Applies the correct socket event and navigation for each status transition,
// mirroring the behaviour of the dashboard "Start Journey" card flow.
void _handleStatusTransition(String next) {
  final bookingId = int.tryParse(widget.booking.id) ?? 0;

  switch (next) {
    case 'Journey Started':
      // Only update status and emit if not already in progress
      if (_currentStatus != 'Journey Started') {
        setState(() => _currentStatus = 'Journey Started');
        // Notify customer immediately
        if (bookingId > 0) SocketService.instance.emitEnRoute(bookingId: bookingId);
      }
      
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => TechnicianActiveJobScreen(
            bookingId: bookingId,
            patientName: widget.booking.customerName,
            patientMobile: widget.booking.customerPhone,
            patientAddress: widget.booking.address,
            patientLat: widget.booking.patientLat,
            patientLng: widget.booking.patientLng,
            hospital: widget.booking.hospital,
            bookingRef: widget.booking.bookingRef,
            referenceNo: widget.booking.referenceNo,
            booking: widget.booking,
            startInEnRoute: true,
          ),
        ),
      ).then((result) {
        if (!mounted) return;
        if (result == kExitToDashboard) {
          Navigator.of(context).pop(kExitToDashboard);
        } else if (result == true) {
          Navigator.of(context).pop(true);
        }
      });
      break;

    case 'Destination Reached':
      setState(() => _currentStatus = 'Destination Reached');
      if (bookingId > 0) SocketService.instance.emitArrived(bookingId: bookingId);
      // The server adds the service charge to the bill on arrival — reload
      // the bill once it has (the charges call also applies it if needed).
      Future.delayed(const Duration(milliseconds: 1500), () async {
        if (!mounted) return;
        await _loadAdditionalCharges();
        await _refreshPaymentInfo();
      });
      break;

    case 'Collection Started':
      setState(() => _currentStatus = 'Collection Started');
      if (bookingId > 0) SocketService.instance.emitCollectionStarted(bookingId: bookingId);
      break;

    case 'Sample Collected':
      // Always through the test checklist (see _confirmSampleChecklist).
      _confirmSampleChecklist();
      break;

    default:
      setState(() => _currentStatus = next);
  }
}

// ── Hand Over to Lab dialog ────────────────────────────────
// Requires both a selected branch/lab and a "received by" name before the
// technician can confirm — final step of the visit, matching the
// handover_branch_id/received_by_name columns added to
// ip_technician_collection for this purpose.
Future<void> _showHandOverToLabDialog() async {
  if (_labBranches.isEmpty) {
    try {
      _labBranches = await ApiService.getBranches();
    } catch (e) {
      debugPrint('[_showHandOverToLabDialog] branch fetch ERROR: $e');
    }
  }
  if (!mounted) return;

  // The technician's own branch (saved at login) is listed first.
  final prefs = await SharedPreferences.getInstance();
  final homeBranchId = (prefs.getInt('branch_id') ?? 0) > 0 ? '${prefs.getInt('branch_id')}' : null;
  if (!mounted) return;

  final receivedByCtrl = TextEditingController();
  BranchModel? selectedBranch;
  // Submission state — the dialog now stays open and shows real progress
  // instead of closing immediately and assuming success (see
  // SocketService.emitHandedToLab: it now awaits a real server
  // acknowledgement instead of firing-and-forgetting).
  bool isSubmitting = false;
  String? submitError;

  showDialog(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) {
        final canConfirm = selectedBranch != null &&
            receivedByCtrl.text.trim().isNotEmpty &&
            !isSubmitting;

        Widget fieldLabel(String text) => Padding(
              padding: const EdgeInsets.only(bottom: TechSpace.sm - 2),
              child: Text(text,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                      color: TechColors.textPrimary)),
            );

        // The branch list opens in its own sheet (search on top, only the
        // list scrolls) — no longer inside this dialog, where it made the
        // whole dialog scroll, title and buttons included.
        Future<void> pickBranch() async {
          if (_labBranches.isEmpty) {
            try { _labBranches = await ApiService.getBranches(); } catch (_) {}
            if (!dialogCtx.mounted) return;
            if (_labBranches.isEmpty) {
              setDialogState(() => submitError = 'Couldn\'t load the branch list. Check the connection and try again.');
              return;
            }
          }
          final picked = await showTechBranchPicker(
            context: dialogCtx,
            branches: _labBranches,
            selectedId: selectedBranch?.id,
            homeBranchId: homeBranchId,
            title: 'Received Branch/Lab',
          );
          if (picked != null && dialogCtx.mounted) {
            setDialogState(() { selectedBranch = picked; submitError = null; });
          }
        }

        return TechDialog(
          icon: Icons.biotech_outlined,
          title: 'Hand Over to Lab?',
          message: 'This will complete the visit and cannot be undone.',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ── Received Branch/Lab ──────────────────────────
              fieldLabel('Received Branch/Lab *'),
              Material(
                color: selectedBranch != null ? TechColors.brandSurface : Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: TechRadius.mdAll,
                  side: BorderSide(
                    color: selectedBranch != null ? TechColors.brand : TechColors.border,
                    width: selectedBranch != null ? 1.4 : 1,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: isSubmitting ? null : pickBranch,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                    child: Row(children: [
                      Icon(Icons.local_hospital_outlined, size: 20,
                          color: selectedBranch != null ? TechColors.brand : TechColors.textHint),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          selectedBranch?.name ?? 'Select branch/lab',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: selectedBranch != null ? FontWeight.w600 : FontWeight.w400,
                            color: selectedBranch != null ? TechColors.textPrimary : TechColors.textHint,
                          ),
                        ),
                      ),
                      const Icon(Icons.expand_more_rounded, size: 22, color: TechColors.textSecondary),
                    ]),
                  ),
                ),
              ),

              const SizedBox(height: TechSpace.lg),

              // ── Received By ───────────────────────────────────
              fieldLabel('Received By *'),
              TextField(
                controller: receivedByCtrl,
                onChanged: (_) => setDialogState(() {}),
                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z ]'))],
                decoration: const InputDecoration(
                  hintText: 'Name of person receiving the samples',
                  prefixIcon: Icon(Icons.person_outline_rounded, size: 20, color: TechColors.textHint),
                ),
              ),

              if (submitError != null) ...[
                const SizedBox(height: TechSpace.md),
                TechBanner(message: submitError!, tone: TechTone.error),
              ],
            ],
          ),
          actions: [
            TechButton.secondary(
              label: 'Cancel', compact: true,
              onPressed: isSubmitting ? null : () => Navigator.pop(dialogCtx),
            ),
            TechButton(
              label: 'Confirm', compact: true,
              loading: isSubmitting,
              onPressed: !canConfirm ? null : () async {
                setDialogState(() {
                  isSubmitting = true;
                  submitError  = null;
                });

                final bookingId = int.tryParse(widget.booking.id) ?? 0;
                final result = await SocketService.instance.emitHandedToLab(
                  bookingId:        bookingId,
                  receivedByName:   receivedByCtrl.text.trim(),
                  handoverBranchId: int.tryParse(selectedBranch!.id),
                );

                if (result['success'] == true) {
                  if (dialogCtx.mounted) Navigator.pop(dialogCtx);
                  if (mounted) {
                    setState(() => _currentStatus = 'Handed to Lab');
                    // Job finished — confirm and go back to the Dashboard
                    // (once the dialog has closed).
                    AppMessages.success(context, 'Sample handed over to the lab. Job complete.');
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _exitScreen();
                    });
                  }
                } else if (dialogCtx.mounted) {
                  setDialogState(() {
                    isSubmitting = false;
                    submitError  = AppMessages.serverMessage(result['message'],
                        fallback: 'We couldn\'t record the handover. Please try again.');
                  });
                }
              },
            ),
          ],
        );
      },
    ),
  );
}

// ── Resume Journey ───────────────────────────────────────

void _resumeJourney() {
  final bookingId = int.tryParse(widget.booking.id) ?? 0;
  
  Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => TechnicianActiveJobScreen(
        bookingId: bookingId,
        patientName: widget.booking.customerName,
        patientMobile: widget.booking.customerPhone,
        patientAddress: widget.booking.address,
        patientLat: widget.booking.patientLat,
        patientLng: widget.booking.patientLng,
        hospital: widget.booking.hospital,
        bookingRef: widget.booking.bookingRef,
        referenceNo: widget.booking.referenceNo,
        booking: widget.booking,
        startInEnRoute: true,
      ),
    ),
  ).then((result) {
    if (!mounted) return;
    if (result == kExitToDashboard) {
      Navigator.of(context).pop(kExitToDashboard);
    } else if (result == true) {
      Navigator.of(context).pop(true);
    }
  });
}
 // ── OTP dialog ────────────────────────────────────────────

  // Nothing paid toward the visit: asks why before the OTP (required, up to
  // 255 characters). Returns the reason, or null if the technician backs out.
  Future<String?> _askNoPaymentReason() async {
    final ctrl = TextEditingController(text: _noPaymentReason ?? '');
    String? error;
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => TechDialog(
          icon: Icons.money_off_rounded,
          tone: TechTone.warning,
          title: 'No payment collected',
          message: 'Enter the reason for not collecting any payment, then verify the OTP.',
          content: TextField(
            controller: ctrl,
            autofocus: true,
            maxLength: 255,
            maxLines: 3,
            minLines: 2,
            textCapitalization: TextCapitalization.sentences,
            onChanged: (_) { if (error != null) setDlg(() => error = null); },
            // Border, focus and error colours come from the technician theme.
            decoration: InputDecoration(
              labelText: 'Reason for no payment *',
              hintText: 'e.g. Customer will pay at report delivery',
              alignLabelWithHint: true,
              errorText: error,
            ),
          ),
          actions: [
            TechButton.secondary(
              label: 'Cancel', compact: true,
              onPressed: () => Navigator.pop(ctx),
            ),
            TechButton(
              label: 'Continue to OTP', compact: true,
              onPressed: () {
                final text = ctrl.text.trim();
                if (text.isEmpty) {
                  setDlg(() => error = 'Please enter the reason');
                  return;
                }
                Navigator.pop(ctx, text);
              },
            ),
          ],
        ),
      ),
    );
    // Disposed after the dialog's closing animation, which still reads it.
    Future.delayed(const Duration(milliseconds: 400), ctrl.dispose);
    return reason;
  }

  // Admin verified the OTP (or another device did): mark this booking OTP
  // Verified, close the OTP dialog if it's open, and tell the technician.
  void _onOtpVerifiedElsewhere(OtpVerifiedEvent e) {
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    if (!mounted || e.bookingId != bookingId) return;
    if (_currentStatus == 'OTP Verified' || _isCompleted) return;
    if (!e.byAdmin) return; // this app's own verify is handled in _verifyOtp
    setState(() { _currentStatus = 'OTP Verified'; _isVerifyingOtp = false; });
    if (_otpDialogOpen) {
      _otpDialogOpen = false;
      Navigator.of(context, rootNavigator: true).pop();
    }
    AppMessages.success(context, 'OTP verified by admin — tap "Hand Over to Lab" to complete',
        duration: const Duration(seconds: 4));
  }

  Future<void> _showOtpDialog() async {
    for (final c in _otpControllers) { c.clear(); }
    setState(() { _otpError = false; _otpErrorText = 'Invalid OTP. Please try again.'; });

    final bookingId = int.tryParse(widget.booking.id) ?? 0;

    // Generate OTP on server and send SMS before opening the dialog
    final genResult = await ApiService.generateBookingOtp(bookingId);
    if (!mounted) return;

    if (genResult == null || genResult['success'] != true) {
      AppMessages.error(context, AppMessages.serverMessage(genResult?['message'],
          fallback: 'We couldn\'t send the OTP to the patient. Please try again.'));
      return;
    }

    final maskedMobile = genResult['maskedMobile'] as String? ??
        widget.booking.customerPhone.replaceRange(3, 7, '****');

    if (!mounted) return;
    // The OTP may already have been verified by admin while it was sending.
    if (_currentStatus == 'OTP Verified') return;
    _otpDialogOpen = true;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => StatefulBuilder(
        // TechDialog scrolls, so the OTP boxes (which open the keyboard
        // straight away) never overflow.
        builder: (ctx, setDialogState) => TechDialog(
          icon: Icons.lock_open_rounded,
          centered: true,
          title: 'Enter Customer OTP',
          message: 'OTP sent to $maskedMobile. Ask the customer to share it.',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 4 OTP boxes
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(4, (i) {
                  final filled = _otpControllers[i].text.isNotEmpty;
                  return Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: i < 3 ? TechSpace.md : 0),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        height: 60,
                        decoration: BoxDecoration(
                          color: _otpError
                              ? TechColors.errorSurface
                              : filled ? TechColors.brandSurface : TechColors.surfaceMuted,
                          borderRadius: TechRadius.mdAll,
                          border: Border.all(
                            color: _otpError
                                ? TechColors.error
                                : filled ? TechColors.brand : TechColors.border,
                            width: 1.5,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: TextField(
                          controller: _otpControllers[i],
                          focusNode: _otpFocusNodes[i],
                          textAlign: TextAlign.center,
                          keyboardType: TextInputType.number,
                          maxLength: 1,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          cursorColor: TechColors.brand,
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: _otpError ? TechColors.error : TechColors.textPrimary,
                          ),
                          decoration: const InputDecoration(
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            filled: false,
                            isCollapsed: true,
                            counterText: '',
                          ),
                          onChanged: (v) {
                            setDialogState(() => _otpError = false);
                            if (v.isNotEmpty && i < 3) {
                              FocusScope.of(ctx).requestFocus(_otpFocusNodes[i + 1]);
                            }
                          },
                        ),
                      ),
                    ),
                  );
                }),
              ),

              if (_otpError) ...[
                const SizedBox(height: TechSpace.md),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  const Icon(Icons.error_outline_rounded, size: 16, color: TechColors.error),
                  const SizedBox(width: 6),
                  Flexible(child: Text(_otpErrorText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 13, color: TechColors.error))),
                ]),
              ],

              const SizedBox(height: TechSpace.sm),

              // Resend OTP
              SizedBox(
                height: TechSize.minTouch,
                child: Center(
                  child: _isResendingOtp
                      ? const SizedBox(width: 18, height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: TechColors.brand))
                      : Row(mainAxisSize: MainAxisSize.min, children: [
                          const Text("Didn't get it?", style: TechText.bodySecondary),
                          TextButton(
                            onPressed: () => _resendOtp(setDialogState),
                            child: const Text('Resend OTP'),
                          ),
                        ]),
                ),
              ),
            ],
          ),
          actions: [
            TechButton.secondary(
              label: 'Cancel', compact: true,
              onPressed: _isVerifyingOtp ? null : () => Navigator.pop(ctx),
            ),
            TechButton(
              label: 'Verify', compact: true,
              loading: _isVerifyingOtp,
              onPressed: _isVerifyingOtp ? null : () => _verifyOtp(ctx, setDialogState),
            ),
          ],
        ),
      ),
    ).whenComplete(() => _otpDialogOpen = false);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _otpFocusNodes[0].requestFocus();
    });
  }

  Future<void> _verifyOtp(BuildContext ctx, StateSetter setDialogState) async {
    final otp = _otpControllers.map((c) => c.text).join();
    if (otp.length < 4) {
      setDialogState(() => _otpError = true);
      return;
    }

    setState(() { _isVerifyingOtp = true; _otpError = false; });
    setDialogState(() {});

    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    final result = await ApiService.verifyBookingOtp(
      bookingId: bookingId,
      otp: otp,
      // Nothing paid yet: the reason the technician gave (_askNoPaymentReason).
      noPaymentReason: _visitPaymentStarted ? null : _noPaymentReason,
    );

    if (!mounted) return;

    if (result?['success'] == true) {
      setState(() { _isVerifyingOtp = false; _currentStatus = 'OTP Verified'; });
      // Pop via the stable outer context (root navigator) rather than the
      // dialog's inner StatefulBuilder ctx, which can go stale across the
      // await above and silently skip the pop while still being "mounted"
      // enough for the earlier check to pass.
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      AppMessages.success(context, 'OTP verified — tap "Hand Over to Lab" to complete',
          duration: const Duration(seconds: 3));
    } else {
      setState(() {
        _isVerifyingOtp = false;
        _otpError       = true;
        _otpErrorText   = AppMessages.serverMessage(result?['message'],
            fallback: 'Incorrect OTP. Please try again.');
      });
      setDialogState(() {});
    }
  }

  Future<void> _resendOtp(StateSetter setDialogState) async {
    setState(() => _isResendingOtp = true);
    setDialogState(() {});

    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    final result    = await ApiService.resendBookingOtp(bookingId);

    if (!mounted) return;
    setState(() => _isResendingOtp = false);
    setDialogState(() {});

    if (result?['success'] == true) {
      for (final c in _otpControllers) { c.clear(); }
      setState(() { _otpError = false; _otpErrorText = 'Invalid OTP. Please try again.'; });
      setDialogState(() {});
      AppMessages.success(context, 'OTP resent successfully');
    } else {
      AppMessages.error(context, AppMessages.serverMessage(result?['message'],
          fallback: 'We couldn\'t resend the OTP. Please try again.'));
    }
  }

  // ── Tests ─────────────────────────────────────────────────

  Future<void> _removeTest(String id) async {
    // Block all removals once OTP has been verified — visit is finalized at that point.
    if (_isFinalized) {
      AppMessages.error(context, 'Tests cannot be changed after OTP verification.');
      return;
    }
    // A booking must always keep at least one test or package.
    if (_selectedTests.length <= 1) {
      AppMessages.error(context, 'At least one test or package must remain in the booking.');
      return;
    }
    final test          = _selectedTests.firstWhere((t) => t['id'] == id, orElse: () => {});
    final bookingItemId = int.tryParse(test['bookingItemId'] ?? '');
    final price         = double.tryParse(test['price'] ?? '0') ?? 0;
    final wasOriginal  = _originalItemIds.contains(id);
    // Remove from UI immediately (optimistic).
    // If the removed test was in the original booking, also subtract its price
    // from _totalAmount — otherwise _serviceCharge = _totalAmount - _originalItemsTotal
    // inflates incorrectly (the original test drops out of _originalItemsTotal
    // while _totalAmount stays high, making the service charge appear to grow).
    setState(() {
      _selectedTests.removeWhere((t) => t['id'] == id);
      if (wasOriginal) {
        _originalItemIds.remove(id);
        _totalAmount = (_totalAmount - price).clamp(0.0, double.infinity);
      }
    });
    if (bookingItemId != null && bookingItemId > 0) {
      final bookingId = int.tryParse(widget.booking.id) ?? 0;
      await _saving(ApiService.removeBookingItem(bookingId: bookingId, bookingItemId: bookingItemId));
    }
  }

  // ── Family member test edits ──────────────────────────────
  // Mirror of _removeTest / _addTest but scoped to a family member's
  // own booking_id. No _totalAmount/_serviceCharge bookkeeping needed
  // because those fields track only the primary patient's payment state.

  // Updates _linkedPatients[i]['amount_due'] for the given family booking so
  // the "₹X due" badge in the card reflects test additions/removals immediately
  // without waiting for a full server reload.
  void _updateFamilyAmountDue(int familyBookingId, double delta) {
    setState(() {
      _linkedPatients = _linkedPatients.map((p) {
        if ((p['booking_id'] as num?)?.toInt() != familyBookingId) return p;
        final oldDue = double.tryParse(p['amount_due']?.toString() ?? '0') ?? 0.0;
        final newDue = oldDue + delta;
        if (newDue < -0.5) {
          // amount_due went negative — the overshoot is a refund owed to the customer.
          _familyPendingRefund[familyBookingId] =
              (_familyPendingRefund[familyBookingId] ?? 0) + (-newDue);
        }
        return {...p, 'amount_due': newDue.clamp(0.0, double.infinity)};
      }).toList();
    });
  }

  Future<void> _removeFamilyTest(String testId, int familyBookingId) async {
    if (_isFinalized) return;
    final items = _familyItems[familyBookingId];
    if (items == null) return;
    if (items.length <= 1) {
      AppMessages.error(context, 'At least one test or package must remain. Remove the member instead.');
      return;
    }
    final test          = items.firstWhere((t) => t['id'] == testId, orElse: () => {});
    final bookingItemId = int.tryParse(test['bookingItemId'] ?? '');
    final price         = double.tryParse(test['price'] ?? '0') ?? 0;
    setState(() => items.removeWhere((t) => t['id'] == testId));
    _updateFamilyAmountDue(familyBookingId, -price);
    if (bookingItemId != null && bookingItemId > 0) {
      await _saving(ApiService.removeBookingItem(bookingId: familyBookingId, bookingItemId: bookingItemId));
    }
  }

  // ✕ on a Visit Members card (members the technician added this visit):
  // confirm, then the member's booking is deleted. The server refuses when the
  // customer booked them, samples are collected, something is paid, or it is
  // the main patient — its message is shown as-is.
  Future<void> _confirmRemoveMember(Map<String, dynamic> member, int memberBookingId) async {
    if (_isFinalized) return;
    final name = (member['patient_name'] as String?)?.trim().isNotEmpty == true
        ? member['patient_name'] as String
        : 'this member';
    final confirmed = await showTechConfirm(
      context,
      icon: Icons.person_remove_outlined,
      title: 'Remove $name?',
      message: '$name and their tests will be removed from this visit.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (confirmed != true || !mounted) return;

    final result = await _saving(ApiService.removeVisitMember(bookingId: memberBookingId));
    if (!mounted) return;
    final ok = result['success'] == true;
    final removeMsg = (result['message'] as String?) ?? (ok ? '$name removed' : 'Could not remove $name');
    ok ? AppMessages.success(context, removeMsg) : AppMessages.error(context, removeMsg);
    if (!ok) return;
    setState(() {
      _linkedPatients = _linkedPatients
          .where((p) => (p['booking_id'] as num?)?.toInt() != memberBookingId)
          .toList();
      _familyItems.remove(memberBookingId);
    });
    await _loadLinkedPatients();
    _refreshPaymentInfo();
  }

  Future<void> _addFamilyTest(Map<String, String> t, int familyBookingId) async {
    if (_isFinalized) return;
    final items = _familyItems[familyBookingId] ?? [];
    if (items.any((x) => x['id'] == t['id'])) return;
    final price = double.tryParse(t['price'] ?? '0') ?? 0;
    setState(() {
      _familyItems[familyBookingId] = [
        ...items,
        {...Map<String, String>.from(t), 'bookingItemId': '', 'collected': 'pending'},
      ];
    });
    _updateFamilyAmountDue(familyBookingId, price);
    final productId = int.tryParse(t['id'] ?? '') ?? 0;
    if (familyBookingId == 0 || productId == 0) return;
    final result = await _saving(ApiService.addBookingItem(bookingId: familyBookingId, productId: productId));
    if (!mounted) return;
    if (result != null) {
      setState(() {
        final list = _familyItems[familyBookingId] ?? [];
        final idx  = list.indexWhere((x) => x['id'] == t['id'] && x['bookingItemId'] == '');
        if (idx != -1) {
          list[idx]['bookingItemId'] = (result['bookingItemId'] as num?)?.toInt().toString() ?? '';
        }
      });
    } else {
      // Revert both the test list and the due amount on failure.
      setState(() {
        _familyItems[familyBookingId]?.removeWhere((x) => x['id'] == t['id'] && x['bookingItemId'] == '');
      });
      _updateFamilyAmountDue(familyBookingId, -price);
      if (mounted) {
        AppMessages.error(context, 'Failed to add test — please retry');
      }
    }
  }

  void _showAddFamilyTestSheet(int familyBookingId) {
    final Map<String, Map<String, String>> pendingTests = {};
    bool adding = false;
    int? familyCategoryId;
    bool familyOffersOnly = false;
    bool sheetListening = false;
    final sheetSearchCtrl = TextEditingController();
    final familyPager = PackagePager();
    familyPager.refresh();

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final already = (_familyItems[familyBookingId] ?? []).map((t) => t['id']).toSet();
          final selectedTotal = pendingTests.values
              .fold<double>(0, (s, t) => s + (double.tryParse(t['price'] ?? '0') ?? 0));
          // TechSheetFrame keeps the sheet above the keyboard and safe area.
          return TechThemeScope(
            child: TechSheetFrame(
              title: 'Add Test / Package',
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Search bar + voice mic
                  Container(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: TechColors.border),
                    ),
                    child: Row(children: [
                      const SizedBox(width: 10),
                      const Icon(Icons.search_rounded, size: 18, color: TechColors.textHint),
                      const SizedBox(width: 6),
                      Expanded(
                        child: TextField(
                          controller: sheetSearchCtrl,
                          autofocus: true,
                          onChanged: (v) => familyPager.setSearch(v),
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            hintText: 'Search tests & packages…',
                            contentPadding: EdgeInsets.symmetric(vertical: 10),
                          ),
                        ),
                      ),
                      if (_speechAvailable)
                        GestureDetector(
                          onTap: adding ? null : () async {
                            if (sheetListening) {
                              _speech.stop();
                              setSheet(() => sheetListening = false);
                              return;
                            }
                            setSheet(() => sheetListening = true);
                            _speech.listen(
                              onResult: (result) {
                                final words = result.recognizedWords;
                                sheetSearchCtrl.text = words;
                                familyPager.setSearch(words);
                              },
                              listenOptions: stt.SpeechListenOptions(
                                listenFor: const Duration(seconds: 10),
                                pauseFor: const Duration(seconds: 3),
                                listenMode: stt.ListenMode.search,
                              ),
                            );
                            await Future.delayed(const Duration(seconds: 10));
                            if (sheetListening) setSheet(() => sheetListening = false);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Icon(
                              sheetListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                              size: 20,
                              color: sheetListening ? TechColors.brand : TechColors.textHint,
                            ),
                          ),
                        ),
                    ]),
                  ),
                  // Category filter chips
                  if (_techCategories.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 36,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        children: [
                          _TechCategoryChip(
                            label: 'Offers',
                            selected: familyOffersOnly,
                            onTap: () {
                              setSheet(() { familyOffersOnly = !familyOffersOnly; familyCategoryId = null; });
                              familyPager.setOffers(familyOffersOnly);
                              if (familyOffersOnly) familyPager.setCategory(null);
                            },
                          ),
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: _TechCategoryChip(
                              label: 'All',
                              selected: familyCategoryId == null && !familyOffersOnly,
                              onTap: () {
                                setSheet(() { familyCategoryId = null; familyOffersOnly = false; });
                                familyPager.setOffers(false);
                                familyPager.setCategory(null);
                              },
                            ),
                          ),
                          ..._techCategories.map((cat) => Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: _TechCategoryChip(
                              label: cat.name,
                              selected: familyCategoryId == cat.id,
                              onTap: () {
                                final next = familyCategoryId == cat.id ? null : cat.id;
                                setSheet(() { familyCategoryId = next; familyOffersOnly = false; });
                                familyPager.setOffers(false);
                                familyPager.setCategory(next);
                              },
                            ),
                          )),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: TechSpace.sm),
                  ListenableBuilder(
                    listenable: familyPager,
                    builder: (_, __) {
                      final results = familyPager.items.where((t) => !already.contains(t.id)).toList();
                      return NotificationListener<ScrollNotification>(
                        onNotification: familyPager.onScroll,
                        child: Container(
                          height: familyPager.loading
                              ? 240
                              : familyPager.failed
                              ? null
                              : results.isEmpty
                              ? 170
                              : (results.length * 48.0).clamp(48.0, 320.0),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: TechRadius.mdAll,
                            border: Border.all(color: TechColors.border),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: familyPager.loading
                              ? const TechPickerSkeleton()
                              : familyPager.failed
                              ? _pickerError(familyPager)
                              : results.isEmpty
                                  ? const TechEmptyState(
                                      icon: Icons.search_off_rounded,
                                      title: 'No tests found',
                                    )
                                  : ListView.separated(
                                      padding: EdgeInsets.zero,
                                      itemCount: results.length + (familyPager.loadingMore ? 1 : 0),
                                      separatorBuilder: (_, __) => const Divider(height: 1),
                                      itemBuilder: (_, i) {
                                        if (i == results.length) {
                                          return const Padding(
                                            padding: EdgeInsets.all(8),
                                            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                                          );
                                        }
                                        final item = results[i];
                                        final id = item.id;
                                        final labOnly = !item.availableForHome;
                                        final tMap = {
                                          'id': id, 'name': item.name,
                                          'category': item.category,
                                          'price': item.finalPrice.toStringAsFixed(0),
                                          'docRequired': item.docRequired ? 'yes' : 'no',
                                          'package_type': item.packageType ?? '',
                                          'test_code': item.testCode ?? '',
                                          'report_status': item.reportStatus,
                                          'param_count': item.paramCount?.toString() ?? '',
                                          'available_for_home': item.availableForHome ? 'yes' : 'no',
                                          'available_for_lab': item.availableForLab ? 'yes' : 'no',
                                        };
                                        return _PickTestRow(
                                          name: item.name,
                                          price: item.finalPrice.toStringAsFixed(0),
                                          isPackage: item.type == 'package',
                                          selected: pendingTests.containsKey(id),
                                          testCode: item.testCode,
                                          reportStatus: item.reportStatus,
                                          paramCount: item.paramCount,
                                          disabled: labOnly,
                                          disabledReason: labOnly ? 'Lab visit only' : null,
                                          onTap: adding
                                              ? null
                                              : () => setSheet(() {
                                                    if (pendingTests.containsKey(id)) {
                                                      pendingTests.remove(id);
                                                    } else {
                                                      pendingTests[id] = tMap;
                                                    }
                                                  }),
                                          infoTest: item,
                                        );
                                      },
                                    ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: TechSpace.lg),
                  Row(children: [
                    Expanded(
                      child: TechButton.secondary(
                        label: 'Cancel',
                        onPressed: adding ? null : () {
                          if (sheetListening) _speech.stop();
                          sheetSearchCtrl.dispose();
                          Navigator.pop(ctx);
                        },
                      ),
                    ),
                    const SizedBox(width: TechSpace.md),
                    Expanded(
                      flex: 2,
                      child: TechButton(
                        loading: adding,
                        label: pendingTests.isEmpty
                            ? 'Select tests to add'
                            : 'Add ${pendingTests.length} · ₹${selectedTotal.toStringAsFixed(0)}',
                        onPressed: (pendingTests.isEmpty || adding) ? null : () async {
                          setSheet(() => adding = true);
                          if (sheetListening) _speech.stop();
                          for (final t in pendingTests.values.toList()) {
                            await _addFamilyTest(t, familyBookingId);
                          }
                          sheetSearchCtrl.dispose();
                          if (ctx.mounted) Navigator.pop(ctx);
                        },
                      ),
                    ),
                  ]),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() => familyPager.dispose());
  }

  Future<void> _addTest(Map<String, String> t) async {
    // Block new tests once OTP has been verified — visit is finalized at that point.
    if (_isFinalized) return;
    if (_selectedTests.any((x) => x['id'] == t['id'])) return;
    // Add optimistically with empty bookingItemId while the API call is in flight
    setState(() {
      _selectedTests.add({...Map<String, String>.from(t), 'bookingItemId': ''});
      _showAddTest = false;
      // Escalate (never de-escalate here) — a test added mid-visit that itself
      // needs a prescription must also trigger the upload/verify gate, not
      // just tests present on the booking when the screen first loaded.
      // _addTest always adds to this screen's own (primary) booking.
      if (t['docRequired'] == 'yes') {
        _docRequired = true;
        if (widget.booking.patientId != null) {
          _patientDocRequired[widget.booking.patientId!] = true;
        }
      }
    });
    final bookingId = int.tryParse(widget.booking.id) ?? 0;
    final productId = int.tryParse(t['id'] ?? '') ?? 0;
    if (bookingId == 0 || productId == 0) return;
    final result = await _saving(ApiService.addBookingItem(bookingId: bookingId, productId: productId));
    if (!mounted) return;
    if (result != null) {
      // Stamp the real bookingItemId on the optimistic entry
      setState(() {
        final idx = _selectedTests.indexWhere(
            (x) => x['id'] == t['id'] && x['bookingItemId'] == '');
        if (idx != -1) {
          _selectedTests[idx]['bookingItemId'] =
              (result['bookingItemId'] as num?)?.toInt().toString() ?? '';
        }
      });
    } else {
      setState(() => _selectedTests.removeWhere(
          (x) => x['id'] == t['id'] && x['bookingItemId'] == ''));
      if (mounted) {
        AppMessages.error(context, 'Failed to add test — please retry');
      }
    }
  }

  // Adds every ticked test/package, one after another through _addTest (same
  // optimistic add, server call, prescription gate and failure message as a
  // single add), then closes the picker.
  Future<void> _addSelectedTests() async {
    if (_isFinalized || _addingTests || _pendingTests.isEmpty) return;
    final picked = _pendingTests.values.toList();
    setState(() => _addingTests = true);
    for (final t in picked) {
      await _addTest(t);
      if (!mounted) return;
    }
    _techPager.setSearch('');
    _addTestSearchCtrl.clear();
    setState(() {
      _addingTests = false;
      _pendingTests.clear();
      _showAddTest = false;
    });
  }

  void _closeAddTest() {
    if (_isListening) _speech.stop();
    _addTestSearchCtrl.clear();
    _techPager.setSearch('');
    setState(() {
      _showAddTest = false;
      _selectedCategoryId = null;
      _isListening = false;
      _pendingTests.clear();
    });
  }

  void _toggleAddTestVoice() async {
    if (_isListening) {
      _speech.stop();
      setState(() => _isListening = false);
      return;
    }
    setState(() => _isListening = true);
    _speech.listen(
      onResult: (result) {
        final words = result.recognizedWords;
        _addTestSearchCtrl.text = words;
        _addTestSearchCtrl.selection = TextSelection.fromPosition(TextPosition(offset: words.length));
        _techPager.setSearch(words);
      },
      listenOptions: stt.SpeechListenOptions(
        listenFor: const Duration(seconds: 10),
        pauseFor: const Duration(seconds: 3),
        listenMode: stt.ListenMode.search,
      ),
    );
  }

  // Collection checklist toggle — purely a per-item tracking flag, does not
  // touch _currentStatus, collection_status, or the sample_collected flow.
  // targetBookingId defaults to this screen's own (primary) booking; pass a
  // family member's own booking_id to toggle one of their items instead —
  // each family member's tests live on their own booking_id (see
  // _loadFamilyDocRequirements), so the update must target the right one.
  // A test's checklist state from ip_booking_items.item_status: 'collected'
  // once ticked. Rows ticked before the switch hold 'completed' — same tick.
  static String _itemState(dynamic raw) {
    final s = raw?.toString().trim().toLowerCase() ?? '';
    return (s == 'collected' || s == 'completed') ? 'collected' : 'pending';
  }

  Future<void> _toggleItemCollected(String testId, bool newValue, {int? targetBookingId}) async {
    final bookingId = targetBookingId ?? int.tryParse(widget.booking.id) ?? 0;
    final isFamily   = targetBookingId != null;
    final list       = isFamily ? _familyItems[bookingId] : _selectedTests;
    if (list == null) return;

    final bookingItemId = int.tryParse(
      list.firstWhere((t) => t['id'] == testId, orElse: () => {})['bookingItemId'] ?? '',
    );
    if (bookingItemId == null || bookingItemId <= 0) return;

    // Optimistic local update.
    setState(() {
      final idx = list.indexWhere((t) => t['id'] == testId);
      if (idx != -1) {
        list[idx]['collected'] = newValue ? 'collected' : 'pending';
        if (newValue) list[idx]['pendingReason'] = ''; // the server clears it too
      }
    });
    final ok = await _saving(ApiService.setBookingItemCollected(
      bookingId: bookingId,
      bookingItemId: bookingItemId,
      collected: newValue,
    ));
    if (!mounted) return;
    if (!ok) {
      // Revert on failure.
      setState(() {
        final idx = list.indexWhere((t) => t['id'] == testId);
        if (idx != -1) list[idx]['collected'] = newValue ? 'pending' : 'collected';
      });
      AppMessages.error(context, 'Failed to update checklist — please retry');
    }
  }

  void _setCategoryFilter(int? categoryId) {
    setState(() { _selectedCategoryId = categoryId; _techOffersOnly = false; _pendingTests.clear(); });
    _techPager.setOffers(false);
    _techPager.setCategory(categoryId);
  }

  void _setTechOffersFilter() {
    setState(() { _techOffersOnly = !_techOffersOnly; _selectedCategoryId = null; _pendingTests.clear(); });
    _techPager.setOffers(_techOffersOnly);
    if (_techOffersOnly) _techPager.setCategory(null);
  }

  // ── Sample-collection proof photo (optional) ─────────────────
  // Camera-only (ImageSource.camera — no gallery option offered, so a
  // technician cannot substitute an old photo). Available any time from
  // "Collection Started" onward via its own section in the UI (see the
  // "Sample Collection Photo" _SectionCard below) — not tied to the moment
  // "Sample Collected" is tapped, so a technician who skips it initially
  // still has a clear way to add (or retake) it later. Optional: cancelling
  // the camera or any upload failure just leaves the previous state as-is,
  // it never blocks anything. Reuses the same two-step upload pipeline as
  // prescription documents: raw bytes → /api/upload → URL, then the URL is
  // linked to this booking_id via saveCollectionProofPhoto. A retake simply
  // calls this again — the server keeps the newest photo as current.
  // patientId/bookingId identify WHICH patient this photo belongs to — the
  // primary patient's own booking, or one family member's own booking_id.
  // Never assume widget.booking.id here, or every family member's photo
  // would overwrite the primary's (or each other's).
  // Why this photo used to get stuck on "Opening camera…": the camera is a
  // separate app, and on low-memory / aggressive-battery phones Android
  // closes MicroLab's screen while it is open. The photo result then never
  // reaches this await, so it only cleared after the timeout, and the photo
  // was lost. The flow below handles that in four ways:
  //   1. The capture is recorded in SharedPreferences before the camera
  //      opens; on return (didChangeAppLifecycleState) or reopening the
  //      screen (initState), _recoverLostProofPhoto fetches the lost photo
  //      with ImagePicker.retrieveLostData() and uploads it.
  //   2. The box shows the real step: Opening camera… / Uploading photo… /
  //      Saving photo….
  //   3. Tapping the box while it waits for the camera or the upload
  //      cancels it (_cancelProofCapture); a late result is ignored via
  //      _proofCaptureToken.
  //   4. Smaller photo (1280px, quality 70 → roughly 200–500KB) so uploads
  //      are quicker on mobile data.
  static const String _pendingProofKey = 'pending_collection_proof_capture';

  Future<void> _captureAndUploadCollectionProof({required int bookingId}) async {
    if (_capturingProofBookingId != null) return;
    if (bookingId <= 0) return;

    final token = ++_proofCaptureToken;
    setState(() {
      _capturingProofBookingId = bookingId;
      _proofStep = _ProofStep.camera;
    });
    await _rememberPendingProof(bookingId: bookingId);

    XFile? image;
    try {
      // The timeout is only a last resort now — a lost result is normally
      // picked up a few seconds after returning (see didChangeAppLifecycleState).
      image = await _picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 70,
        maxWidth: 1280,
        maxHeight: 1280,
      ).timeout(const Duration(seconds: 60), onTimeout: () => null);
    } catch (e) {
      debugPrint('[CollectionProof] camera error: $e');
      if (token == _proofCaptureToken) {
        await _forgetPendingProof();
        _endProofCapture();
        if (mounted) AppMessages.error(context, AppMessages.friendlyError(e));
      }
      return;
    }

    // Cancelled from the box, or already handled by the recovery path.
    if (token != _proofCaptureToken) return;

    if (image == null) {
      // Technician backed out of the camera — fine, the photo is optional.
      await _forgetPendingProof();
      _endProofCapture();
      return;
    }

    await _forgetPendingProof();
    await _uploadProofPhoto(image: image, bookingId: bookingId, token: token);
  }

  // Upload + link to the booking, shared by a normal capture and a recovered
  // one. Shows "Uploading photo…" then "Saving photo…" on the box.
  Future<void> _uploadProofPhoto({
    required XFile image,
    required int bookingId,
    required int token,
  }) async {
    void step(_ProofStep s) {
      if (mounted && token == _proofCaptureToken) setState(() => _proofStep = s);
    }

    try {
      step(_ProofStep.uploading);
      final bytes = await image.readAsBytes();
      final url = await ApiService.uploadFile(bytes.toList(), image.name);
      if (token != _proofCaptureToken) return; // cancelled meanwhile
      if (url == null) {
        if (mounted) AppMessages.error(context, 'We couldn\'t upload the photo. Please check your connection and try again.');
        return;
      }

      step(_ProofStep.saving);
      final saved = await ApiService.saveCollectionProofPhoto(bookingId: bookingId, imageUrl: url);
      if (token != _proofCaptureToken) return;
      if (!saved) {
        if (mounted) AppMessages.error(context, 'We couldn\'t save the photo. Please try again.');
        return;
      }

      if (mounted) {
        setState(() => _proofUrlByBookingId[bookingId] = url);
        AppMessages.success(context, 'Collection photo added');
      }
    } catch (e) {
      debugPrint('[CollectionProof] upload error: $e');
      if (mounted && token == _proofCaptureToken) {
        AppMessages.error(context, 'We couldn\'t upload the photo. ${AppMessages.friendlyError(e)}');
      }
    } finally {
      if (token == _proofCaptureToken) _endProofCapture();
    }
  }

  // ✕ on a collection photo: confirm, then remove it on the server and show
  // the empty "Take Collection Photo" box again.
  Future<void> _confirmRemoveCollectionProof({required int bookingId, required String patientName}) async {
    final ok = await showTechConfirm(
      context,
      icon: Icons.hide_image_outlined,
      title: 'Remove photo?',
      message: 'The collection photo for $patientName will be removed. You can take a new one afterwards.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (ok != true || !mounted) return;

    setState(() => _removingProofBookingId = bookingId);
    final result = await ApiService.deleteCollectionProofPhoto(bookingId);
    if (!mounted) return;
    if (result['success'] == true) {
      setState(() {
        _proofUrlByBookingId[bookingId] = null;
        _removingProofBookingId = null;
      });
      AppMessages.success(context, 'Photo removed');
    } else {
      setState(() => _removingProofBookingId = null);
      AppMessages.error(context, result['error'] != null
          ? 'We couldn\'t remove the photo. ${AppMessages.friendlyError(result['error'])}'
          : AppMessages.serverMessage(result['message'],
              fallback: 'We couldn\'t remove the photo. Please try again.'));
    }
  }

  // Tapping the box while it waits (camera or upload). A result that turns
  // up later is ignored because the token has moved on.
  Future<void> _cancelProofCapture() async {
    if (_capturingProofBookingId == null || _proofStep == _ProofStep.saving) return;
    debugPrint('[CollectionProof] cancelled by technician at step=$_proofStep');
    _proofCaptureToken++;
    await _forgetPendingProof();
    _endProofCapture();
    if (mounted) AppMessages.info(context, 'Photo cancelled. Tap the box to take it again.');
  }

  // Always clears the busy flag, even if the widget has unmounted — only the
  // setState() call needs the mounted guard. (Gating the reset itself on
  // mounted previously left the flag stuck and every later tap a no-op.)
  void _endProofCapture() {
    _capturingProofBookingId = null;
    _proofStep = _ProofStep.camera;
    if (mounted) setState(() {});
  }

  // Recovers a photo whose camera result was lost because Android closed
  // this screen while the camera was open (Android only). Runs on opening
  // the screen, and a few seconds after returning from the camera if no
  // result came. Only acts on a capture that this flow recorded, and only
  // for this visit's booking — so it never picks up a prescription photo.
  // When nothing is recoverable, a normal (just slow) camera result can
  // still arrive, so the box keeps waiting — the technician can tap to
  // cancel, and the 60s timeout is the final fallback.
  Future<void> _recoverLostProofPhoto({bool fromResume = false}) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final pending = await _readPendingProof();
    if (pending == null || pending.screenBookingId != widget.booking.id) return;

    LostDataResponse lost;
    try {
      lost = await _picker.retrieveLostData();
    } catch (e) {
      debugPrint('[CollectionProof] retrieveLostData failed: $e');
      return;
    }

    final file = (lost.files != null && lost.files!.isNotEmpty) ? lost.files!.first : lost.file;
    if (lost.isEmpty || file == null) {
      debugPrint('[CollectionProof] no lost photo to recover (fromResume=$fromResume exception=${lost.exception?.code})');
      // Opening the screen fresh: a recorded capture with nothing to recover
      // is stale (the app was closed mid-camera and the photo is gone).
      if (!fromResume) await _forgetPendingProof();
      return;
    }
    await _forgetPendingProof();

    debugPrint('[CollectionProof] recovered lost photo for booking=${pending.bookingId}');
    final token = ++_proofCaptureToken;
    if (mounted) {
      setState(() {
        _capturingProofBookingId = pending.bookingId;
        _proofStep = _ProofStep.uploading;
      });
    }
    await _uploadProofPhoto(
      image: file, bookingId: pending.bookingId, token: token,
    );
  }

  Future<void> _rememberPendingProof({required int bookingId}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pendingProofKey, '${widget.booking.id}|$bookingId');
    } catch (_) {}
  }

  Future<void> _forgetPendingProof() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_pendingProofKey);
    } catch (_) {}
  }

  // Stored as "<screen booking id>|<photo booking id>". An entry from the
  // previous build ("<screen>|<patient id>|<booking id>") still reads: the
  // booking id is always the last part.
  Future<({String screenBookingId, int bookingId})?> _readPendingProof() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final parts = prefs.getString(_pendingProofKey)?.split('|');
      if (parts == null || parts.length < 2) return null;
      final bid = int.tryParse(parts.last);
      if (bid == null) return null;
      return (screenBookingId: parts.first, bookingId: bid);
    } catch (_) {
      return null;
    }
  }

  // ── Document ──────────────────────────────────────────────

  void _showDocSourcePicker({required int targetBookingId, required int targetPatientId}) {
    showTechSheet<void>(
      context: context,
      title: 'Upload document',
      subtitle: 'Add a photo of the prescription',
      builder: (_) => Column(mainAxisSize: MainAxisSize.min, children: [
        TechOptionCard(
          icon: Icons.camera_alt_outlined,
          title: 'Camera',
          subtitle: 'Take a photo now',
          onTap: () {
            Navigator.pop(context);
            _pickDoc(ImageSource.camera, targetBookingId: targetBookingId, targetPatientId: targetPatientId);
          },
        ),
        const SizedBox(height: TechSpace.md),
        TechOptionCard(
          icon: Icons.photo_library_outlined,
          title: 'Gallery',
          subtitle: 'Choose from your photos',
          onTap: () {
            Navigator.pop(context);
            _pickDoc(ImageSource.gallery, targetBookingId: targetBookingId, targetPatientId: targetPatientId);
          },
        ),
      ]),
    );
  }

  Future<void> _pickDoc(ImageSource source, {required int targetBookingId, required int targetPatientId}) async {
    if (_docIsPicking || _docUploads.length >= _docMaxFiles) return;
    setState(() => _docIsPicking = true);
    try {
      if (source == ImageSource.gallery) {
        // Same 5MB-upload-cap / slow-mobile-upload reasoning as the
        // collection-proof camera capture above — a gallery photo can be
        // just as large as a fresh camera shot.
        final images = await _picker.pickMultiImage(imageQuality: 80, maxWidth: 1600, maxHeight: 1600);
        if (images.isNotEmpty) {
          final toAdd = images.take(_docMaxFiles - _docUploads.length);
          for (final f in toAdd) {
            final bytes = await f.readAsBytes();
            final placeholder = _TechPresDoc(
              bytes: bytes, fileName: f.name,
              uploadedAt: DateTime.now(), isUploading: true,
              patientId: targetPatientId,
            );
            setState(() => _docUploads.add(placeholder));
            _uploadDoc(placeholder, bytes, f.name, targetBookingId: targetBookingId, targetPatientId: targetPatientId);
          }
        }
      } else {
        final image = await _picker.pickImage(
          source: ImageSource.camera,
          imageQuality: 80,
          maxWidth: 1600,
          maxHeight: 1600,
        ).timeout(const Duration(seconds: 90), onTimeout: () => null);
        if (image != null) {
          final bytes = await image.readAsBytes();
          final placeholder = _TechPresDoc(
            bytes: bytes, fileName: image.name,
            uploadedAt: DateTime.now(), isUploading: true,
            patientId: targetPatientId,
          );
          setState(() => _docUploads.add(placeholder));
          _uploadDoc(placeholder, bytes, image.name, targetBookingId: targetBookingId, targetPatientId: targetPatientId);
        }
      }
    } catch (e) {
      debugPrint('Error picking image: $e');
    }
    setState(() => _docIsPicking = false);
  }

  Future<void> _uploadDoc(
    _TechPresDoc placeholder,
    Uint8List bytes,
    String fileName, {
    required int targetBookingId,
    required int targetPatientId,
  }) async {
    final bookingId = targetBookingId;
    final patientId = targetPatientId;
    debugPrint('[_uploadDoc] starting — bookingId=$bookingId patientId=$patientId fileName=$fileName');
    try {
      // Step 1: upload file binary → get URL
      final url = await ApiService.uploadFile(bytes.toList(), fileName);
      debugPrint('[_uploadDoc] upload result — url=$url');
      if (url == null || !mounted) {
        setState(() => _docUploads.remove(placeholder));
        return;
      }
      // Step 2: save URL linked to booking → get docId
      final docId = await _saving(ApiService.savePrescriptionDoc(
        bookingId: bookingId, patientId: patientId, imageUrl: url,
      ));
      debugPrint('[_uploadDoc] savePrescriptionDoc result — docId=$docId');
      if (!mounted) return;
      setState(() {
        final idx = _docUploads.indexOf(placeholder);
        if (idx == -1) return;
        if (docId != null) {
          _docUploads[idx] = _TechPresDoc(
            docId: docId, url: url, fileName: fileName,
            uploadedAt: DateTime.now(), docStatus: 'pending_review',
            patientId: patientId,
            uploadedBy: 'technician',
          );
        } else {
          _docUploads.removeAt(idx);
          AppMessages.error(context, 'Upload failed — please retry');
        }
      });
    } catch (e) {
      debugPrint('[_uploadDoc] ERROR: $e');
      if (mounted) setState(() => _docUploads.remove(placeholder));
    }
  }

  // Takes the doc object itself (not a raw index) — the Prescription section
  // now renders per-patient FILTERED sublists, so an index local to one
  // patient's thumbnails would not line up with _docUploads's own indices.
  void _viewDocImage(_TechPresDoc doc) {
    final index = _docUploads.indexOf(doc);
    if (index == -1) return;
    Navigator.push(context, MaterialPageRoute(
        builder: (_) => _DocImageViewerPage(images: _docUploads, initialIndex: index)));
  }

  // Reuses the same full-screen viewer as prescription docs — wraps the
  // single collection-proof URL in a _TechPresDoc since that's what the
  // viewer expects, there's just one image and no delete action here.
  void _viewCollectionProofImage(String? url) {
    if (url == null) return;
    Navigator.push(context, MaterialPageRoute(
        builder: (_) => _DocImageViewerPage(
              images: [_TechPresDoc(url: url, fileName: 'collection_proof.jpg', uploadedAt: DateTime.now())],
              initialIndex: 0,
            )));
  }

  Future<void> _deleteDocImage(_TechPresDoc doc) async {
    if (doc.isUploading) return; // wait for upload to finish first
    debugPrint('[_deleteDocImage] deleting docId=${doc.docId} patientId=${doc.patientId}');
    if (doc.docId != null) {
      final ok = await _saving(ApiService.deletePrescription(doc.docId!));
      if (!ok || !mounted) return;
    }
    setState(() {
      _docUploads.remove(doc);
      if (_docUploads.isEmpty) _docVerified = false;
    });
  }

  // Verifies every saved document, or just [only] (one patient's). Returns
  // false if any could not be verified.
  Future<bool> _markDocsVerified({List<_TechPresDoc>? only}) async {
    bool anyFailed = false;
    for (final doc in only ?? List.of(_docUploads)) {
      if (doc.docId != null && !doc.isVerified) {
        final ok = await _saving(ApiService.verifyPrescription(doc.docId!));
        if (ok && mounted) {
          setState(() => doc.docStatus = 'verified');
        } else {
          anyFailed = true;
        }
      }
    }
    if (!mounted) return !anyFailed;
    // Derive _docVerified from actual per-doc status rather than forcing it
    // true — a failed verify call must not silently satisfy the "Sample
    // Collected" gate for a document still pending_review server-side.
    setState(() => _docVerified = _docUploads.isNotEmpty && _docUploads.every((d) => d.isVerified));
    if (anyFailed) {
      AppMessages.error(context, 'Some documents could not be verified — please retry.');
    }
    return !anyFailed;
  }

  // Banner near the top while a prescription still needs the technician.
  Widget _prescriptionAlert() {
    final docs = _unverifiedDocs;
    final summary = '${docs.length} doctor prescription${docs.length == 1 ? '' : 's'} to verify';
    final names = {
      for (final d in docs) _visitPatients.firstWhere((v) => v['id'] == d.patientId, orElse: () => const {})['name'],
    }.whereType<String>().join(', ');
    return Material(
      color: TechColors.warningSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: TechRadius.mdAll,
        side: BorderSide(color: TechColors.warning),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _scrollToPrescriptions,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          child: Row(children: [
            const Icon(Icons.assignment_late_outlined, color: TechColors.warning),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Patient uploaded a doctor prescription', style: TechText.cardTitle),
                const SizedBox(height: 2),
                Text(summary, style: TechText.caption),
                if (names.isNotEmpty) Text(names, style: TechText.caption, overflow: TextOverflow.ellipsis),
                Text('Verify before collecting the sample.',
                    style: TechText.caption.copyWith(fontWeight: FontWeight.w700, color: TechColors.warning)),
              ]),
            ),
            const Text('Review', style: TextStyle(fontWeight: FontWeight.w700, color: TechColors.brand)),
            const Icon(Icons.chevron_right_rounded, color: TechColors.brand),
          ]),
        ),
      ),
    );
  }

  // ── Payment ───────────────────────────────────────────────

  void _showCompleteSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) {
          // The same state and handlers as before; only the layout changed.
          final allPaid    = _unpaidMembers.isEmpty;
          final otpDone    = _currentStatus == 'OTP Verified' || _isCompleted;
          // Nothing paid yet → OTP is the alternative to paying, and needs a
          // reason first (_askNoPaymentReason). After any payment it is the
          // next step, with no reason.
          final otpIsAlternative = !_visitPaymentStarted && !allPaid;
          final mq = MediaQuery.of(ctx);

          // Same entry point as the Collect Payment card: a family with
          // 2+ members owing is asked single vs individual payment.
          void onCollectPayment() {
            Navigator.pop(ctx);
            _startPayment(onDone: () {
              Future.delayed(
                  const Duration(milliseconds: 300), _showCompleteSheet);
            });
          }

          Future<void> onVerifyOtp() async {
            Navigator.pop(ctx);
            if (!_visitPaymentStarted) {
              final reason = await _askNoPaymentReason();
              if (reason == null || !mounted) return;
              _noPaymentReason = reason;
            }
            _showOtpDialog();
          }

          return Align(
            alignment: Alignment.bottomCenter,
            // Tablets: keep the sheet a readable width.
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 560,
                maxHeight: mq.size.height * 0.9,
              ),
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(20, 0, 20, mq.padding.bottom + 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Drag handle + close (✕)
                      const TechSheetHandleBar(),

                      // Header
                      const Text('Complete Booking',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700,
                              color: AppColors.textPrimary, letterSpacing: -0.2)),
                      const SizedBox(height: 4),
                      Text(
                        '${widget.booking.customerName}${widget.booking.referenceNo != null ? '  ·  #${widget.booking.referenceNo}' : ''}',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                      ),
                      const SizedBox(height: 22),

                      // Payment: the primary section
                      _CompletePaymentCard(
                        allPaid: allPaid,
                        amountDue: '₹${_inr(_unpaidTotal)}',
                        // Same figures as the Collect Payment card: everyone
                        // on the visit who still owes (main + family members).
                        memberCount: _unpaidMembers.length,
                        note: allPaid
                            ? 'All payments collected'
                            : (_unpaidMembers.length == 1 && _livePaymentStatus == 'paid')
                                ? '₹${_inr(_liveAmountPaid)} already paid · additional amount due'
                                : 'Partial payment accepted',
                        onCollect: allPaid ? null : onCollectPayment,
                      ),

                      if (otpIsAlternative && !otpDone) ...[
                        const SizedBox(height: 18),
                        const _OrSeparator(),
                        const SizedBox(height: 18),
                        // Secondary: OTP without payment
                        SizedBox(
                          height: 50,
                          child: OutlinedButton.icon(
                            onPressed: onVerifyOtp,
                            icon: const Icon(Icons.lock_open_rounded, size: 18),
                            label: const Text('Verify OTP without payment'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: _kCompleteBrand,
                              side: const BorderSide(color: _kCompleteBrand, width: 1.2),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                              textStyle: const TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        const Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: EdgeInsets.only(top: 1),
                              child: Icon(Icons.info_outline_rounded,
                                  size: 15, color: AppColors.textSecondary),
                            ),
                            SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                "A reason is required when payment isn't collected. You'll enter it before the OTP.",
                                style: TextStyle(
                                    fontSize: 12, height: 1.4,
                                    color: AppColors.textSecondary),
                              ),
                            ),
                          ],
                        ),
                      ] else ...[
                        // Payment started (or nothing owed): OTP is the next step.
                        const SizedBox(height: 14),
                        _CompleteOtpRow(
                          done: otpDone,
                          primary: allPaid,
                          onVerify: otpDone ? null : onVerifyOtp,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  // ── Payment method + amount picker ────────────────────────
  // Lets the technician choose Cash or Razorpay, and optionally collect less
  // than the full amount due — a partial payment, with the remaining balance
  // settled later (e.g. at report delivery) rather than blocking this visit.
  Future<Map<String, dynamic>?> _showPaymentMethodSheet({
    required double maxAmount,
    required String subtitle,
    bool allowPartial = true,
  }) {
    // The due can carry paise (older fares, offer prices) — the box, the
    // limit shown and the check all use the same exact 2-decimal amount.
    maxAmount = (maxAmount * 100).round() / 100;
    final amountCtrl = TextEditingController(text: _inr(maxAmount));
    final reasonCtrl = TextEditingController();
    String method = 'RAZORPAY';
    String? errorText;
    String? reasonError;
    // Less than the full due → a partial payment, which needs a reason.
    double enteredAmount() => ((double.tryParse(amountCtrl.text) ?? 0) * 100).round() / 100;
    bool isPartial() => allowPartial && enteredAmount() > 0 && enteredAmount() < maxAmount - 0.001;
    return showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        // TechSheetFrame keeps the sheet above the keyboard (viewInsets) and
        // the bottom safe area, and scrolls when space is short.
        builder: (ctx, setSheet) => TechThemeScope(
          child: TechSheetFrame(
            title: 'Collect Payment',
            subtitle: subtitle,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (allowPartial) ...[
                  const _SheetFieldLabel('Amount to collect'),
                  TextField(
                    controller: amountCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}'))],
                    // Always rebuilds: the reason field follows the amount.
                    onChanged: (_) => setSheet(() { errorText = null; reasonError = null; }),
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700,
                        color: TechColors.textPrimary),
                    decoration: InputDecoration(
                      prefixText: '₹ ',
                      prefixStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700,
                          color: TechColors.textSecondary),
                      errorText: errorText,
                      helperText: 'Full amount due: ₹${_inr(maxAmount)} — enter less to pay partially',
                      helperMaxLines: 2,
                    ),
                  ),
                  // Only for a partial payment — not needed when paying in full.
                  if (isPartial()) ...[
                    const SizedBox(height: TechSpace.lg),
                    const _SheetFieldLabel('Reason for partial payment *'),
                    TextField(
                      controller: reasonCtrl,
                      maxLength: 255,
                      maxLines: 2,
                      minLines: 1,
                      textCapitalization: TextCapitalization.sentences,
                      onChanged: (_) { if (reasonError != null) setSheet(() => reasonError = null); },
                      decoration: InputDecoration(
                        hintText: 'Why is only part of the amount being paid?',
                        errorText: reasonError,
                      ),
                    ),
                  ],
                ] else
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: TechSpace.lg, vertical: 14),
                    decoration: const BoxDecoration(
                      color: TechColors.brandSurface,
                      borderRadius: TechRadius.mdAll,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Amount', style: TechText.bodySecondary),
                        Text('₹${_inr(maxAmount)}',
                            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700,
                                color: TechColors.textPrimary)),
                      ],
                    ),
                  ),
                const SizedBox(height: TechSpace.xl),

                const _SheetFieldLabel('Payment method'),
                Row(children: [
                  Expanded(
                    child: _PaymentMethodChip(
                      label: 'Razorpay',
                      icon: Icons.credit_card_rounded,
                      selected: method == 'RAZORPAY',
                      onTap: () => setSheet(() => method = 'RAZORPAY'),
                    ),
                  ),
                  const SizedBox(width: TechSpace.sm),
                  Expanded(
                    child: _PaymentMethodChip(
                      label: 'UPI QR',
                      icon: Icons.qr_code_rounded,
                      selected: method == 'QR',
                      onTap: () => setSheet(() => method = 'QR'),
                    ),
                  ),
                  const SizedBox(width: TechSpace.sm),
                  Expanded(
                    child: _PaymentMethodChip(
                      label: 'Cash',
                      icon: Icons.payments_outlined,
                      selected: method == 'CASH',
                      onTap: () => setSheet(() => method = 'CASH'),
                    ),
                  ),
                ]),
                const SizedBox(height: TechSpace.xxl),

                TechButton(
                  icon: method == 'CASH' ? Icons.check_rounded
                      : method == 'QR' ? Icons.qr_code_2_rounded
                      : Icons.arrow_forward_rounded,
                  label: method == 'CASH' ? 'Confirm Cash Received'
                      : method == 'QR' ? 'Generate QR Code'
                      : 'Continue to Razorpay',
                  onPressed: () {
                    final amt = enteredAmount();
                    if (amt <= 0) { setSheet(() => errorText = 'Enter an amount greater than 0'); return; }
                    if (amt > maxAmount + 0.001) { setSheet(() => errorText = 'Cannot exceed ₹${_inr(maxAmount)}'); return; }
                    final reason = reasonCtrl.text.trim();
                    if (isPartial() && reason.isEmpty) {
                      setSheet(() => reasonError = 'Please enter the reason for partial payment');
                      return;
                    }
                    Navigator.pop(ctx, {
                      'method': method,
                      'amount': amt,
                      'partialReason': isPartial() ? reason : null,
                    });
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static const _cancelReasons = <String, String>{
    'vehicle_issue':       'Vehicle issue',
    'personal_emergency':  'Personal emergency',
    'unreachable_patient': 'Unable to reach patient',
    'other':               'Other',
  };

  Future<Map<String, dynamic>?> _showCancelJobSheet() {
    String? reason;
    final noteCtrl = TextEditingController();
    String? errorText;
    return showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        // TechSheetFrame keeps the sheet above the keyboard and safe area.
        builder: (ctx, setSheet) => TechThemeScope(
          child: TechSheetFrame(
            title: "Can't make it?",
            subtitle: 'This job will be released and re-dispatched to another technician. The patient keeps their booking.',
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // One choice, same values as before (single-select).
                ..._cancelReasons.entries.map((e) => Padding(
                      padding: const EdgeInsets.only(bottom: TechSpace.sm),
                      child: TechOptionCard(
                        icon: switch (e.key) {
                          'vehicle_issue'       => Icons.two_wheeler_rounded,
                          'personal_emergency'  => Icons.medical_services_outlined,
                          'unreachable_patient' => Icons.phone_disabled_outlined,
                          _                     => Icons.more_horiz_rounded,
                        },
                        title: e.value,
                        selected: reason == e.key,
                        onTap: () => setSheet(() { reason = e.key; errorText = null; }),
                        trailing: Icon(
                          reason == e.key
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_unchecked_rounded,
                          color: reason == e.key ? TechColors.brand : TechColors.textHint,
                        ),
                      ),
                    )),
                if (errorText != null) ...[
                  const SizedBox(height: TechSpace.xs),
                  TechBanner(message: errorText!, tone: TechTone.error),
                ],
                const SizedBox(height: TechSpace.md),
                TextField(
                  controller: noteCtrl,
                  maxLines: 2,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(
                    hintText: 'Add a note (optional)',
                  ),
                ),
                const SizedBox(height: TechSpace.xl),
                TechButton.destructive(
                  icon: Icons.logout_rounded,
                  label: 'Confirm — Release Job',
                  onPressed: () {
                    if (reason == null) { setSheet(() => errorText = 'Select a reason'); return; }
                    Navigator.pop(ctx, {'reason': reason, 'note': noteCtrl.text.trim()});
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _cancelJob() async {
    final choice = await _showCancelJobSheet();
    if (choice == null || !mounted) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(
        child: Material(
          color: Colors.white,
          borderRadius: TechRadius.lgAll,
          child: SizedBox(width: 200, child: TechLoadingState(label: 'Releasing job…')),
        ),
      ),
    );
    final result = await ApiService.cancelAssignedBooking(
      bookingId: int.tryParse(widget.booking.id) ?? 0,
      reason:    choice['reason'] as String,
      note:      (choice['note'] as String?)?.isEmpty == true ? null : choice['note'] as String?,
    );
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // close loading dialog

    if (result['success'] == true) {
      AppMessages.success(context, 'Job released — it has been re-dispatched.');
      Navigator.pop(context, true);
    } else {
      AppMessages.error(context, AppMessages.serverMessage(result['message'],
          fallback: 'We couldn\'t release this job. Please try again.'));
    }
  }

  // Technician reschedule: pick one of my own free times; I keep the job.
  // Pops with 'rescheduled' so the Dashboard reloads the list at the new time.
  void _rescheduleJob() async {
    final picked = await showModalBottomSheet<_RescheduleChoice>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _TechRescheduleSheet(
        customerName: widget.booking.customerName,
        currentWhen: '${_formatDate(widget.booking.date)} · ${widget.booking.timeSlot}',
      ),
    );
    if (picked == null || !mounted) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(
        child: Material(
          color: Colors.white,
          borderRadius: TechRadius.lgAll,
          child: SizedBox(width: 200, child: TechLoadingState(label: 'Rescheduling…')),
        ),
      ),
    );
    final result = await ApiService.rescheduleAssignedBooking(
      bookingId: int.tryParse(widget.booking.id) ?? 0,
      availableSlotId: picked.availableSlotId,
    );
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // close loading dialog

    if (result['success'] == true) {
      AppMessages.success(context, AppMessages.serverMessage(result['message'],
          fallback: 'Booking moved to ${picked.label}.'));
      Navigator.pop(context, kRescheduled);
    } else {
      AppMessages.error(context, AppMessages.serverMessage(result['message'],
          fallback: 'We couldn\'t reschedule this booking. Please try again.'));
    }
  }

  void _collectPayment({VoidCallback? onDone}) async {
    final choice = await _showPaymentMethodSheet(
      maxAmount: _amountDue,
      subtitle: 'Tests + service charge due for ${widget.booking.customerName}',
    );
    if (choice == null || !mounted) return;
    final method = choice['method'] as String;
    final amount = choice['amount'] as double;
    final partialReason = choice['partialReason'] as String?;

    if (method == 'CASH') {
      await _collectCashPayment(amount: amount, partialReason: partialReason, onDone: onDone);
      return;
    }

    if (method == 'QR') {
      final bookingId = int.tryParse(widget.booking.id) ?? 0;
      final paymentId = await _showQrPaymentSheet(bookingId: bookingId, amount: amount, partialReason: partialReason);
      if (!mounted) return;
      if (paymentId != null) {
        final stillDue = amount < _amountDue;
        setState(() {
          _sessionPaymentCollected += amount;
          _livePaymentStatus       = stillDue ? 'partial' : 'paid';
        });
        AppMessages.success(context, 'UPI payment of ₹${_inr(amount)} received');
        onDone?.call();
        _refreshPaymentInfo();
      }
      return;
    }

    setState(() => _isProcessingPayment = true);

    final options = {
      'key': AppConstants.razorpayKeyId,
      'amount': (amount * 100).round(),
      'name': 'MicroLab',
      'description': _selectedTests.map((t) => t['name']).join(', '),
      'prefill': {
        'contact': widget.booking.customerPhone,
        'name': widget.booking.customerName,
      },
      'notes': {
        'booking_id': widget.booking.id,
        'note': 'Test amount (service charge already paid)',
      },
      'theme': {'color': '#0A5C4A'},
    };

    openRazorpay(
      options: options,
      onSuccess: (paymentId) {
        // Capture amount before state changes
        final paidAmount      = amount;
        final bookingId       = int.tryParse(widget.booking.id) ?? 0;
        final stillDue        = paidAmount < _amountDue;
        setState(() {
          _isProcessingPayment     = false;
          _sessionPaymentCollected += paidAmount;
          _livePaymentStatus       = stillDue ? 'partial' : 'paid';
        });
        AppMessages.success(context, 'Payment of ₹${_inr(paidAmount)} received. Ref: $paymentId');
        onDone?.call();
        // Persist to DB and refresh live payment state from server
        () async {
          final ok = await ApiService.collectPayment(
            bookingId: bookingId,
            razorpayPaymentId: paymentId,
            amount: paidAmount,
            paymentMethod: 'RAZORPAY',
            partialReason: partialReason,
          );
          if (mounted) _refreshPaymentInfo();
          if (!ok && mounted) {
            AppMessages.warning(context,
                'Payment received, but it didn\'t save to MicroLab. Note the ref $paymentId and tell support.',
                duration: const Duration(seconds: 8));
          }
        }();
      },
      onError: (msg) {
        setState(() => _isProcessingPayment = false);
        AppMessages.isPaymentCancelled(msg)
            ? AppMessages.info(context, AppMessages.paymentError(msg))
            : AppMessages.error(context, AppMessages.paymentError(msg));
      },
    );
  }

  // Cash counterpart to _collectPayment — no Razorpay checkout, just a direct
  // server record. Supports the same partial-amount capability.
  Future<void> _collectCashPayment({required double amount, String? partialReason, VoidCallback? onDone}) async {
    setState(() => _isProcessingPayment = true);
    final bookingId      = int.tryParse(widget.booking.id) ?? 0;
    final stillDue       = amount < _amountDue;

    final ok = await ApiService.collectPayment(
      bookingId: bookingId,
      amount: amount,
      paymentMethod: 'CASH',
      partialReason: partialReason,
    );
    if (!mounted) return;
    setState(() {
      _isProcessingPayment = false;
      if (ok) {
        _sessionPaymentCollected += amount;
        _livePaymentStatus       = stillDue ? 'partial' : 'paid';
      }
    });
    if (ok) {
      AppMessages.success(context, '₹${_inr(amount)} cash received');
      onDone?.call();
      _refreshPaymentInfo();
    } else {
      AppMessages.error(context, 'Failed to record cash payment — please retry');
    }
  }

  // Collect payment for a visit-member's sibling booking (separate from the parent's payment)
  void _collectVisitMemberPayment({
    required int siblingBookingId,
    required double amountDue,
    required String patientName,
  }) async {
    if (amountDue <= 0) return;
    final choice = await _showPaymentMethodSheet(
      maxAmount: amountDue,
      subtitle: 'Tests due for $patientName',
    );
    if (choice == null || !mounted) return;
    final method = choice['method'] as String;
    final amount = choice['amount'] as double;
    final partialReason = choice['partialReason'] as String?;
    final stillDue = amount < amountDue;

    void applyLocalUpdate(String paymentId) {
      if (!mounted) return;
      setState(() {
        _linkedPatients = _linkedPatients.map((p) {
          if ((p['booking_id'] as num?)?.toInt() == siblingBookingId) {
            return {...p, 'payment_status': stillDue ? 'partial' : 'paid', 'amount_due': stillDue ? amountDue - amount : 0.0};
          }
          return p;
        }).toList();
      });
      AppMessages.success(context, '₹${_inr(amount)} received for $patientName. Ref: $paymentId');
    }

    if (method == 'CASH') {
      final ok = await ApiService.collectPayment(
        bookingId: siblingBookingId,
        amount: amount,
        paymentMethod: 'CASH',
        partialReason: partialReason,
      );
      if (ok) {
        applyLocalUpdate('cash');
      } else if (mounted) {
        AppMessages.error(context, 'Failed to record cash payment — please retry');
      }
      if (mounted) _loadLinkedPatients();
      return;
    }

    if (method == 'QR') {
      final paymentId = await _showQrPaymentSheet(bookingId: siblingBookingId, amount: amount, partialReason: partialReason);
      if (paymentId != null && mounted) {
        applyLocalUpdate(paymentId);
        _loadLinkedPatients();
      }
      return;
    }

    final options = {
      'key': AppConstants.razorpayKeyId,
      'amount': (amount * 100).round(),
      'name': 'MicroLab',
      'description': 'Tests for $patientName',
      'prefill': {
        'contact': widget.booking.customerPhone,
        'name': patientName,
      },
      'notes': {
        'booking_id': siblingBookingId.toString(),
        'note': 'Visit member payment',
      },
      'theme': {'color': '#0A5C4A'},
    };

    openRazorpay(
      options: options,
      onSuccess: (paymentId) async {
        // Optimistic UI update
        applyLocalUpdate(paymentId);
        final ok = await ApiService.collectPayment(
          bookingId: siblingBookingId,
          razorpayPaymentId: paymentId,
          amount: amount,
          paymentMethod: 'RAZORPAY',
          partialReason: partialReason,
        );
        if (!ok && mounted) {
          AppMessages.warning(context,
              'Payment received, but it didn\'t save to MicroLab. Note the ref $paymentId and tell support.',
              duration: const Duration(seconds: 8));
        }
        // Refresh the list to get accurate server state
        if (mounted) _loadLinkedPatients();
      },
      onError: (msg) {
        if (mounted) {
          AppMessages.isPaymentCancelled(msg)
              ? AppMessages.info(context, AppMessages.paymentError(msg))
              : AppMessages.error(context, AppMessages.paymentError(msg));
        }
      },
    );
  }

  // Shows a QR code sheet and polls until the customer pays or cancels.
  // Returns the Razorpay payment ID on success, null if dismissed without payment.
  // Pass [bookingIds] for combined family QR so the server validates against total due.
  Future<String?> _showQrPaymentSheet({
    required int bookingId,
    required double amount,
    List<int>? bookingIds,
    String? partialReason,
  }) async {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      isDismissible: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _QrPaymentSheet(bookingId: bookingId, amount: amount, bookingIds: bookingIds, partialReason: partialReason),
    );
  }

  // Collects a single combined payment (Razorpay or Cash) for all unpaid
  // bookings (parent + siblings), at the full combined amount — partial
  // payment is not supported here, since splitting a partial amount fairly
  // across multiple bookings has no well-defined rule. For partial payment,
  // collect each booking individually via _collectPayment/_collectVisitMemberPayment.
  // For Razorpay, each booking's ip_payment_transactions row is updated
  // individually using the same Razorpay payment ID — existing per-booking
  // data structure is not changed. For Cash, each booking gets its own
  // separate collectPayment call (no shared gateway reference to reuse).
  void _collectAllPayment({VoidCallback? onDone}) async {
    final unpaidItems = <Map<String, dynamic>>[];

    if (!_paymentDone && _amountDue > 0) {
      unpaidItems.add({
        'bookingId': int.tryParse(widget.booking.id) ?? 0,
        'amount':    _amountDue,
        'name':      widget.booking.customerName,
        'isParent':  true,
      });
    }
    for (final p in _linkedPatients) {
      final sibId = (p['booking_id'] as num?)?.toInt();
      final due   = double.tryParse(p['amount_due']?.toString() ?? '0') ?? 0.0;
      if (sibId != null && due > 0) {
        unpaidItems.add({
          'bookingId': sibId,
          'amount':    due,
          'name':      p['patient_name'] as String? ?? 'Visit Member',
          'isParent':  false,
        });
      }
    }
    if (unpaidItems.length < 2) return;

    final totalAmount = unpaidItems.fold<double>(0, (s, i) => s + (i['amount'] as double));

    final choice = await _showPaymentMethodSheet(
      maxAmount: totalAmount,
      subtitle: 'Combined payment · ${unpaidItems.length} members',
    );
    if (choice == null || !mounted) return;
    final method        = choice['method'] as String;
    final enteredAmount = choice['amount'] as double;
    final partialReason = choice['partialReason'] as String?;

    // Sequential/waterfall allocation: fill each booking's due amount in list
    // order (parent first, then siblings) until the entered amount runs out.
    // A booking with zero allocated here is untouched — no collectPayment call,
    // its payment_status stays exactly as it was.
    double remaining = enteredAmount;
    final allocations = unpaidItems.map((item) {
      final due       = item['amount'] as double;
      final allocated = remaining <= 0 ? 0.0 : (remaining >= due ? due : remaining);
      remaining -= allocated;
      return {...item, 'allocated': allocated};
    }).toList();
    final toCharge = allocations.where((a) => (a['allocated'] as double) > 0).toList();

    void applySuccessState(String paymentRef) {
      setState(() {
        _isProcessingPayment = false;
        for (final a in allocations) {
          final allocated = a['allocated'] as double;
          if (allocated <= 0) continue;
          final due        = a['amount'] as double;
          final fullyPaid  = allocated >= due;
          if (a['isParent'] == true) {
            _sessionPaymentCollected += allocated;
            if (fullyPaid) {
              _livePaymentStatus = 'paid';
            } else {
              _livePaymentStatus = 'partial';
            }
          } else {
            final sibId = a['bookingId'] as int;
            _linkedPatients = _linkedPatients.map((p) {
              if ((p['booking_id'] as num?)?.toInt() != sibId) return p;
              return {
                ...p,
                'payment_status': fullyPaid ? 'paid' : 'partial',
                'amount_due':     (due - allocated).clamp(0, due),
              };
            }).toList();
          }
        }
      });
      AppMessages.success(context, '₹${_inr(enteredAmount)} received · $paymentRef');
    }

    if (method == 'CASH') {
      setState(() => _isProcessingPayment = true);
      var allOk = true;
      for (final a in toCharge) {
        final ok = await ApiService.collectPayment(
          bookingId:     a['bookingId'] as int,
          amount:        a['allocated'] as double,
          paymentMethod: 'CASH',
          partialReason: partialReason,
        );
        if (!ok) allOk = false;
      }
      if (!mounted) return;
      applySuccessState('cash');
      if (!allOk) {
        AppMessages.warning(context,
            'Some cash payments didn\'t save to MicroLab. Please tell support which patients paid.',
            duration: const Duration(seconds: 8));
      }
      _refreshPaymentInfo();
      _loadLinkedPatients();
      onDone?.call();
      return;
    }

    if (method == 'QR') {
      final allBookingIds = toCharge.map((a) => a['bookingId'] as int).toList();
      final primaryId     = allBookingIds.first;
      final paymentId     = await _showQrPaymentSheet(
        bookingId:  primaryId,
        amount:     enteredAmount,
        bookingIds: allBookingIds.length > 1 ? allBookingIds : null,
        partialReason: partialReason,
      );
      if (!mounted) return;
      if (paymentId != null) {
        setState(() => _isProcessingPayment = true);
        var allOk = true;
        for (final a in toCharge) {
          final ok = await ApiService.collectPayment(
            bookingId:         a['bookingId'] as int,
            razorpayPaymentId: paymentId,
            amount:            a['allocated'] as double,
            paymentMethod:     'QR',
            partialReason:     partialReason,
          );
          if (!ok) allOk = false;
        }
        if (mounted) {
          applySuccessState(paymentId);
          if (!allOk) {
            AppMessages.warning(context,
                'QR payment received, but it didn\'t save for every member. Note ref $paymentId and tell support.',
                duration: const Duration(seconds: 8));
          }
          _refreshPaymentInfo();
          _loadLinkedPatients();
          onDone?.call();
        }
      }
      if (mounted) setState(() => _isProcessingPayment = false);
      return;
    }

    setState(() => _isProcessingPayment = true);

    openRazorpay(
      options: {
        // Same configured key as every other payment (was a hard-coded test key).
        'key':         AppConstants.razorpayKeyId,
        'amount':      (enteredAmount * 100).round(),
        'name':        'MicroLab',
        'description': 'Combined payment · ${unpaidItems.length} members',
        'prefill': {
          'contact': widget.booking.customerPhone,
          'name':    widget.booking.customerName,
        },
        'notes': {
          'booking_ids': unpaidItems.map((i) => i['bookingId'].toString()).join(','),
          'note':        'Combined visit payment',
        },
        'theme': {'color': '#0A5C4A'},
      },
      onSuccess: (paymentId) async {
        if (!mounted) return;
        applySuccessState(paymentId);
        // Persist each booking's record individually with the same Razorpay ID
        var allOk = true;
        for (final a in toCharge) {
          final ok = await ApiService.collectPayment(
            bookingId:         a['bookingId'] as int,
            razorpayPaymentId: paymentId,
            amount:            a['allocated'] as double,
            paymentMethod:     'RAZORPAY',
            partialReason:     partialReason,
          );
          if (!ok) allOk = false;
        }
        if (mounted) {
          if (!allOk) {
            AppMessages.warning(context,
                'Payment received, but it didn\'t save to MicroLab for every member. Note the ref $paymentId and tell support.',
                duration: const Duration(seconds: 8));
          }
          _refreshPaymentInfo();
          _loadLinkedPatients();
          onDone?.call();
        }
      },
      onError: (msg) {
        if (mounted) {
          setState(() => _isProcessingPayment = false);
          AppMessages.isPaymentCancelled(msg)
              ? AppMessages.info(context, AppMessages.paymentError(msg))
              : AppMessages.error(context, AppMessages.paymentError(msg));
        }
      },
    );
  }

  // ── Family payment choice ─────────────────────────────────
  // Everyone on this visit who still owes something: the main patient (if
  // their booking isn't fully paid) and each family member with an amount due.
  List<({int bookingId, String name, double amount, bool isParent})> get _unpaidMembers => [
        if (!_paymentDone && _amountDue > 0)
          (bookingId: int.tryParse(widget.booking.id) ?? 0,
           name: widget.booking.customerName, amount: _amountDue, isParent: true),
        for (final p in _linkedPatients)
          if ((p['booking_id'] as num?) != null &&
              (double.tryParse(p['amount_due']?.toString() ?? '0') ?? 0.0) > 0)
            (bookingId: (p['booking_id'] as num).toInt(),
             name: p['patient_name'] as String? ?? 'Visit Member',
             amount: double.tryParse(p['amount_due']?.toString() ?? '0') ?? 0.0,
             isParent: false),
      ];

  double get _unpaidTotal => _unpaidMembers.fold(0.0, (s, m) => s + m.amount);

  // Collect one member's payment (Cash or Razorpay, full or partial).
  void _collectForMember(({int bookingId, String name, double amount, bool isParent}) m,
      {VoidCallback? onDone}) {
    if (m.isParent) {
      _collectPayment(onDone: onDone);
    } else {
      _collectVisitMemberPayment(siblingBookingId: m.bookingId, amountDue: m.amount, patientName: m.name);
    }
  }

  // Entry point for every "collect payment" tap. One member owing → that
  // payment directly. A family with 2+ members owing → ask once how they want
  // to pay: one combined payment, or individually in any order. Partial
  // amounts are allowed either way (entered in the payment sheet).
  Future<void> _startPayment({VoidCallback? onDone}) async {
    final members = _unpaidMembers;
    if (members.isEmpty) return;
    if (members.length == 1) {
      _collectForMember(members.first, onDone: onDone);
      return;
    }

    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => TechDialog(
        title: 'How would the family like to pay?',
        message: '₹${_inr(_unpaidTotal)} due for ${members.length} members',
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TechOptionCard(
            icon: Icons.payments_outlined,
            title: 'Single payment',
            subtitle: 'One payment of ₹${_inr(_unpaidTotal)} for all ${members.length} members',
            onTap: () => Navigator.pop(ctx, 'combined'),
          ),
          const SizedBox(height: TechSpace.md),
          TechOptionCard(
            icon: Icons.people_alt_outlined,
            title: 'Individual payments',
            subtitle: 'Each member pays their own amount, in any order',
            onTap: () => Navigator.pop(ctx, 'individual'),
          ),
        ]),
        actions: [
          TechButton.text(
            label: 'Cancel', expand: true,
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    setState(() => _familyPayMode = mode);

    if (mode == 'combined') {
      _collectAllPayment(onDone: onDone);
    } else {
      _showIndividualPaySheet(onDone: onDone);
    }
  }

  // Individual mode: every member who still owes, each with their own
  // "Collect" button — the technician picks whoever is paying now.
  void _showIndividualPaySheet({VoidCallback? onDone}) {
    final members = _unpaidMembers;
    showTechSheet<void>(
      context: context,
      title: 'Individual payments',
      subtitle: 'Choose who is paying now. Partial amounts are allowed.',
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final m in members)
            Padding(
              padding: const EdgeInsets.only(bottom: TechSpace.md),
              child: TechOptionCard(
                icon: m.isParent ? Icons.person_rounded : Icons.person_outline_rounded,
                title: m.name,
                subtitle: m.isParent ? 'Main member' : 'Family member',
                onTap: () {
                  Navigator.pop(ctx);
                  _collectForMember(m, onDone: onDone);
                },
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text('₹${_inr(m.amount)}',
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700,
                          color: TechColors.textPrimary)),
                  const SizedBox(width: 4),
                  const Icon(Icons.chevron_right_rounded, color: TechColors.textHint),
                ]),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentStep = _journeySteps.firstWhere(
      (s) => s.status == _currentStatus,
      orElse: () => _journeySteps.first,
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitScreen();
      },
      // Technician look for this screen only (inputs, buttons, cards).
      child: TechThemeScope(
      child: Scaffold(
      backgroundColor: const Color(0xFFF3F5F4),
      appBar: AppBar(
        backgroundColor: AppColors.brandGreen,
        foregroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 20),
          tooltip: 'Back',
          onPressed: _exitScreen,
        ),
        // Row 1: title + icons. The title starts right after the back
        // arrow and shrinks (never cut) if 4 icons leave too little room.
        titleSpacing: 0,
        title: const FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text('Manage Booking',
              style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
        ),
        // Row 2: Booking No. · Ref No. across the full width.
        bottom: _bookingNumbersBar(),
        actions: [
          // Refresh button — fetches live journey status + payment info from DB
          _isReloading
              ? const Padding(
                  padding: EdgeInsets.only(right: 14),
                  child: Center(
                    child: SizedBox(
                      width: 18, height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70),
                    ),
                  ),
                )
              : IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.refresh_rounded, color: Colors.white),
                  tooltip: 'Refresh',
                  onPressed: _reloadBookingData,
                ),
          if (widget.booking.customerPhone.isNotEmpty)
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.phone_outlined, color: Colors.white),
              tooltip: 'Call customer',
              onPressed: () => launchUrl(Uri.parse('tel:+91${widget.booking.customerPhone}')),
            ),
          // Only before travel starts — matches the server-side gate exactly
          // (collection_status must still be 'assigned').
          if (_currentStatus == 'Confirmed') ...[
            // Move to another of my free times and keep the job.
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.event_repeat_rounded, color: Colors.white),
              tooltip: 'Reschedule',
              onPressed: _rescheduleJob,
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.cancel_outlined, color: Colors.white),
              tooltip: "Can't make it",
              onPressed: _cancelJob,
            ),
          ],
          const SizedBox(width: 4),
        ],
      ),
      body: Center(
        // Tablets: keep the cards a readable width.
        child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: RefreshIndicator(
        onRefresh: _reloadBookingData,
        color: AppColors.brandGreen,
        child: ListView(
        controller: _listCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(TechSpace.lg, TechSpace.lg, TechSpace.lg, 120),
        children: [

          // ── Booking & customer header ─────────────────────
          _bookingHeaderCard(currentStep),
          const SizedBox(height: 14),

          // ── Prescriptions waiting for the technician ──────
          if (!_isFinalized && !_docsLoading && _unverifiedDocs.isNotEmpty) ...[
            _prescriptionAlert(),
            const SizedBox(height: 14),
          ],

          // ── Journey Status Stepper ────────────────────────
          _SectionCard(
            title: 'Journey Status',
            icon: Icons.alt_route_rounded,
            child: Column(
              children: [
                ...List.generate(_journeySteps.length, (i) {
                  final step = _journeySteps[i];
                  final isDone = i < _currentStepIndex;
                  final isCurrent = i == _currentStepIndex;
                  final isLast = i == _journeySteps.length - 1;

                  return IntrinsicHeight(
                    child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Column(children: [
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 300),
                          width: 34, height: 34,
                          decoration: BoxDecoration(
                            color: isDone || isCurrent
                                ? step.color
                                : TechColors.surfaceMuted,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: isDone || isCurrent
                                  ? step.color
                                  : TechColors.border,
                              width: 1.5,
                            ),
                            // Current step gets a soft halo.
                            boxShadow: isCurrent
                                ? [BoxShadow(color: step.color.withValues(alpha: 0.25), blurRadius: 0, spreadRadius: 4)]
                                : null,
                          ),
                          child: Icon(
                            isDone ? Icons.check_rounded : step.icon,
                            size: 16,
                            color: isDone || isCurrent
                                ? Colors.white
                                : AppColors.textHint,
                          ),
                        ),
                        if (!isLast)
                          Expanded(
                            child: Container(
                              width: 2,
                              color: i < _currentStepIndex
                                  ? AppColors.brandGreen
                                  : AppColors.divider,
                            ),
                          ),
                      ]),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(bottom: isLast ? 0 : 12, top: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(step.label,
                                  style: TextStyle(
                                    fontSize: isCurrent ? 14 : 13,
                                    fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                                    color: isCurrent
                                        ? step.color
                                        : isDone
                                            ? TechColors.textPrimary
                                            : TechColors.textHint,
                                  )),
                              if (isCurrent)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(step.description,
                                      style: TextStyle(
                                          fontSize: 12, color: step.color.withValues(alpha: 0.85))),
                                ),
                            ],
                          ),
                        ),
                      ),
          // Same action as the bottom bar button (see _currentAction).
          if (isCurrent && _currentAction != null) ...[
  const SizedBox(width: 8),
  Material(
    color: _currentStatus == 'Journey Started' ? const Color(0xFF1565C0) : step.color,
    shape: const StadiumBorder(),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: _currentAction!.onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(
              _currentAction!.label,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 2),
            const Icon(Icons.chevron_right_rounded, size: 18, color: Colors.white),
          ]),
        ),
      ),
    ),
  ),
],
                    ],
                  ));
                }),
              ],
            ),
            
          ),

          const SizedBox(height: 14),

          // ── Visit Members (Same Location) ─────────────────
          _SectionCard(
            title: 'Family Members',
            icon: Icons.group_outlined,
            // Locked look once the visit is finalized — no new members after OTP.
            trailing: _HeaderAction(
              label: 'Add member',
              icon: Icons.person_add_alt_1_outlined,
              onTap: _isFinalized ? null : _openAddVisitMemberSheet,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_failed.contains('members'))
                  TechRetryBanner(
                    message: "We couldn't load the family members of this visit.",
                    onRetry: () => _retry(const ['members']),
                  )
                else if (_linkedPatients.isEmpty && !_loaded.contains('members'))
                  const TechMemberSkeleton()
                // Explainer only while there are no members yet.
                else if (_linkedPatients.isEmpty)
                  const Text(
                    'Family members at this address who also need a test during this visit.',
                    style: TechText.bodySecondary,
                  ),

                if (_linkedPatients.isNotEmpty) ...[
                  ..._linkedPatients.map((c) {
                    final amountDue   = double.tryParse(c['amount_due']?.toString() ?? '0') ?? 0.0;
                    final totalAmount = double.tryParse(c['total_amount']?.toString() ?? '0') ?? 0.0;
                    final isPaid      = amountDue <= 0;
                    final hasPayment  = (c['booking_id'] as num?) != null && totalAmount > 0;
                    final memberBookingId = (c['booking_id'] as num?)?.toInt();
                    final memberItems     = memberBookingId != null ? _familyItems[memberBookingId] : null;
                    // ✕ only for members the technician added this visit, while
                    // nothing is collected or paid for them. Members from the
                    // customer's booking stay (the server checks all of it again).
                    final addedByTech  = c['source_channel'] == 'technician_app';
                    final anyCollected = memberItems?.any((t) => t['collected'] == 'collected') ?? false;
                    final paidSome     = totalAmount - amountDue > 0.009;
                    final canRemove    = !_isFinalized && memberBookingId != null && addedByTech
                        && !anyCollected && !paidSome;
                    final pname = (c['patient_name'] ?? '').toString();
                    // referring_doctor holds "self" for a self-referral.
                    final doctor   = c['doctor_name']?.toString().trim() ?? '';
                    final referral = doctor.isEmpty
                        ? ''
                        : doctor.toLowerCase() == 'self'
                            ? 'Referred: Self'
                            : 'Referred: ${RegExp(r'^dr\.?\s', caseSensitive: false).hasMatch(doctor) ? doctor : 'Dr. $doctor'}';
                    final ref     = (c['reference_no'] as String?)?.trim() ?? '';
                    final subLine = [if (ref.isNotEmpty) ref, if (referral.isNotEmpty) referral].join(' · ');
                    return Container(
                      margin: EdgeInsets.only(bottom: c == _linkedPatients.last ? 0 : TechSpace.sm),
                      padding: const EdgeInsets.fromLTRB(12, 10, 4, 6),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: TechRadius.mdAll,
                        border: Border.all(color: TechColors.border),
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          // From Collection Started the letter avatar becomes
                          // this member's own sample-photo tile.
                          if (_showCollectionChecklist && memberBookingId != null)
                            _proofPhotoTile(
                              bookingId: memberBookingId,
                              name: pname.toUpperCase(),
                              size: 56,
                            )
                          else
                            CircleAvatar(
                              radius: 16,
                              backgroundColor: TechColors.brandSurface,
                              child: Text(pname.isNotEmpty ? pname[0].toUpperCase() : '?',
                                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                                      color: TechColors.brand)),
                            ),
                          const SizedBox(width: 10),
                          Expanded(child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                [pname, (c['patient_mobile'] ?? '').toString()]
                                    .where((s) => s.isNotEmpty).join(' · '),
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                                    color: TechColors.textPrimary),
                              ),
                              if (subLine.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(subLine, style: TechText.caption),
                                ),
                            ],
                          )),
                          if (hasPayment)
                            Padding(
                              padding: const EdgeInsets.only(top: 2, left: TechSpace.sm),
                              child: isPaid
                                  ? const TechStatusChip(label: 'Paid', icon: Icons.check_rounded, tone: TechTone.success)
                                  : TechStatusChip(label: '₹${_inr(amountDue)} due', tone: TechTone.info),
                            ),
                          if (canRemove)
                            IconButton(
                              onPressed: () => _confirmRemoveMember(c, memberBookingId),
                              tooltip: 'Remove member',
                              icon: const Icon(Icons.close_rounded, size: 20, color: TechColors.textSecondary),
                            )
                          else
                            const SizedBox(width: TechSpace.sm),
                        ]),
                        // Family member's tests — always shown (edit + checklist).
                        if (memberBookingId != null && memberItems != null && memberItems.isNotEmpty) ...[
                          const Padding(
                            padding: EdgeInsets.only(right: TechSpace.sm),
                            child: Divider(height: 16),
                          ),
                          for (final t in memberItems)
                            _CompactTestRow(
                              name: t['name'] ?? '',
                              price: t['price'] ?? '0',
                              isPackage: t['category'] == 'Package',
                              showChecklist: _showCollectionChecklist,
                              collected: t['collected'] == 'collected',
                              onToggle: () => _toggleItemCollected(
                                t['id'] ?? '', t['collected'] != 'collected',
                                targetBookingId: memberBookingId,
                              ),
                              onRemove: _isFinalized
                                  ? null
                                  : () => _removeFamilyTest(t['id'] ?? '', memberBookingId),
                            ),
                        ],
                        if (memberBookingId != null && memberItems == null && c['patient_id'] != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(0, TechSpace.sm, TechSpace.sm, 0),
                            child: _failed.contains('items$memberBookingId')
                                ? TechRetryBanner(
                                    message: "We couldn't load this member's tests.",
                                    onRetry: () {
                                      setState(() => _failed.remove('items$memberBookingId'));
                                      _loadMemberItems(c);
                                    },
                                  )
                                : const TechTestRowsSkeleton(count: 1, bordered: false),
                          ),
                        if (!_isFinalized && memberBookingId != null)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: () => _showAddFamilyTestSheet(memberBookingId),
                              icon: const Icon(Icons.add_rounded, size: 18),
                              label: const Text('Add test'),
                              style: TextButton.styleFrom(
                                foregroundColor: TechColors.brand,
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                                minimumSize: const Size(48, 36),
                                textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ),
                        if (memberBookingId != null &&
                            (_familyPendingRefund[memberBookingId] ?? 0) > 0.5) ...[
                          const SizedBox(height: TechSpace.sm),
                          Padding(
                            padding: const EdgeInsets.only(right: TechSpace.sm),
                            child: TechBanner(
                              tone: TechTone.warning,
                              message: 'Refund ₹${_inr((_familyPendingRefund[memberBookingId]!))} pending',
                            ),
                          ),
                        ],
                      ]),
                    );
                  }),
                ],
              ],
            ),
          ),

          const SizedBox(height: 14),

          // ── Tests ──────────────────────────────────────────
          _SectionCard(
            title: 'Tests & Packages',
            icon: Icons.science_outlined,
            // Locked look once the visit is finalized (OTP Verified / Handed to Lab).
            trailing: (!_isCompleted && !_showAddTest)
                ? _HeaderAction(
                    label: 'Add',
                    icon: Icons.add_rounded,
                    onTap: _isFinalized ? null : () => setState(() => _showAddTest = true),
                  )
                : null,
            child: _itemsLoading
                ? const TechTestRowsSkeleton()
                : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_failed.contains('items'))
                  Padding(
                    padding: const EdgeInsets.only(bottom: TechSpace.md),
                    child: TechRetryBanner(
                      message: "We couldn't load the tests of this booking.",
                      onRetry: () => _retry(const ['items']),
                    ),
                  )
                else if (_selectedTests.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(bottom: TechSpace.md),
                    child: Text('No tests on this booking yet.',
                        textAlign: TextAlign.center, style: TechText.bodySecondary),
                  ),
                // One bordered list; the collected/pending toggle (from
                // "Collection Started") is the row's leading icon. Purely a
                // per-item tracking toggle: does not gate "Sample Collected".
                if (_selectedTests.isNotEmpty) ...[
                  _DividedList(children: [
                    for (final t in _selectedTests)
                      _CompactTestRow(
                        name: t['name'] ?? '',
                        price: t['price'] ?? '0',
                        isPackage: t['category'] == 'Package',
                        showChecklist: _showCollectionChecklist,
                        collected: t['collected'] == 'collected',
                        onToggle: () => _toggleItemCollected(t['id'] ?? '', t['collected'] != 'collected'),
                        // No ✕ once the visit is finalized (OTP Verified or Handed to Lab).
                        onRemove: _isFinalized ? null : () { _removeTest(t['id'] ?? ''); },
                      ),
                  ]),
                  const SizedBox(height: TechSpace.sm),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(children: [
                      Text(
                        _showCollectionChecklist
                            ? '${_selectedTests.where((t) => t['collected'] == 'collected').length} of ${_selectedTests.length} collected'
                            : '${_selectedTests.length} ${_selectedTests.length == 1 ? 'item' : 'items'}',
                        style: TechText.caption,
                      ),
                      const Spacer(),
                      Text(
                        'Total ₹${_inr(_testsTotal)}',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                            color: TechColors.textPrimary),
                      ),
                    ]),
                  ),
                ],

                if (_showAddTest) ...[
                  const SizedBox(height: TechSpace.sm),
                  // Search bar + voice
                  Container(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: TechColors.border),
                    ),
                    child: Row(children: [
                      const SizedBox(width: 10),
                      const Icon(Icons.search_rounded, size: 18, color: TechColors.textHint),
                      const SizedBox(width: 6),
                      Expanded(
                        child: TextField(
                          controller: _addTestSearchCtrl,
                          autofocus: true,
                          onChanged: (v) => _techPager.setSearch(v),
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            hintText: 'Search tests & packages…',
                            contentPadding: EdgeInsets.symmetric(vertical: 10),
                          ),
                        ),
                      ),
                      if (_speechAvailable)
                        GestureDetector(
                          onTap: _addingTests ? null : _toggleAddTestVoice,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Icon(
                              _isListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                              size: 20,
                              color: _isListening ? TechColors.brand : TechColors.textHint,
                            ),
                          ),
                        ),
                      IconButton(
                        onPressed: _addingTests ? null : _closeAddTest,
                        icon: const Icon(Icons.close_rounded, size: 18, color: TechColors.textHint),
                        visualDensity: VisualDensity.compact,
                      ),
                    ]),
                  ),
                  const SizedBox(height: 8),
                  // Category chips
                  if (_techCategories.isNotEmpty)
                    SizedBox(
                      height: 36,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        children: [
                          _TechCategoryChip(
                            label: 'Offers',
                            selected: _techOffersOnly,
                            onTap: _setTechOffersFilter,
                          ),
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: _TechCategoryChip(
                              label: 'All',
                              selected: _selectedCategoryId == null && !_techOffersOnly,
                              onTap: () => _setCategoryFilter(null),
                            ),
                          ),
                          ..._techCategories.map((cat) => Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: _TechCategoryChip(
                              label: cat.name,
                              selected: _selectedCategoryId == cat.id,
                              onTap: () => _setCategoryFilter(
                                  _selectedCategoryId == cat.id ? null : cat.id),
                            ),
                          )),
                        ],
                      ),
                    ),
                  const SizedBox(height: TechSpace.sm),
                  // Multi-select: tick any number of tests/packages, then
                  // "Add N selected" adds them all. Ticks survive changing
                  // the search text because _pendingTests stores the full data.
                  ListenableBuilder(
                    listenable: _techPager,
                    builder: (context, _) {
                      final alreadyIds = _selectedTests.map((t) => t['id']).toSet();
                      final results = _techPager.items.where((t) => !alreadyIds.contains(t.id)).toList();
                      final selectedTotal = _pendingTests.values.fold<double>(
                          0, (s, t) => s + (double.tryParse(t['price'] ?? '0') ?? 0));
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          NotificationListener<ScrollNotification>(
                            onNotification: _techPager.onScroll,
                            child: Container(
                              height: _techPager.loading
                                  ? 240
                                  : _techPager.failed
                                  ? null
                                  : results.isEmpty
                                  ? 170
                                  : (results.length * 48.0).clamp(48.0, 320.0),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: TechRadius.mdAll,
                                border: Border.all(color: TechColors.border),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: _techPager.loading
                                  ? const TechPickerSkeleton()
                                  : _techPager.failed
                                  ? _pickerError(_techPager)
                                  : results.isEmpty
                                      ? const TechEmptyState(
                                          icon: Icons.search_off_rounded,
                                          title: 'No tests found',
                                        )
                                      : ListView.separated(
                                          padding: EdgeInsets.zero,
                                          itemCount: results.length + (_techPager.loadingMore ? 1 : 0),
                                          separatorBuilder: (_, __) => const Divider(height: 1),
                                          itemBuilder: (_, i) {
                                            if (i == results.length) {
                                              return const Padding(
                                                padding: EdgeInsets.all(8),
                                                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                                              );
                                            }
                                            final item = results[i];
                                            final id = item.id;
                                            final labOnly = !item.availableForHome;
                                            final tMap = {
                                              'id': id, 'name': item.name,
                                              'category': item.category,
                                              'price': item.finalPrice.toStringAsFixed(0),
                                              'docRequired': item.docRequired ? 'yes' : 'no',
                                              'package_type': item.packageType ?? '',
                                              'test_code': item.testCode ?? '',
                                              'report_status': item.reportStatus,
                                              'param_count': item.paramCount?.toString() ?? '',
                                              'available_for_home': item.availableForHome ? 'yes' : 'no',
                                              'available_for_lab': item.availableForLab ? 'yes' : 'no',
                                            };
                                            return _PickTestRow(
                                              name: item.name,
                                              price: item.finalPrice.toStringAsFixed(0),
                                              isPackage: item.type == 'package',
                                              selected: _pendingTests.containsKey(id),
                                              testCode: item.testCode,
                                              reportStatus: item.reportStatus,
                                              paramCount: item.paramCount,
                                              disabled: labOnly,
                                              disabledReason: labOnly ? 'Lab visit only' : null,
                                              onTap: _addingTests
                                                  ? null
                                                  : () => setState(() {
                                                        if (_pendingTests.containsKey(id)) {
                                                          _pendingTests.remove(id);
                                                        } else {
                                                          _pendingTests[id] = tMap;
                                                        }
                                                      }),
                                              infoTest: item,
                                            );
                                          },
                                        ),
                            ),
                          ),
                          const SizedBox(height: TechSpace.md),
                          Row(children: [
                            Expanded(
                              child: TechButton.secondary(
                                onPressed: _addingTests ? null : _closeAddTest,
                                label: 'Cancel',
                                compact: true,
                              ),
                            ),
                            const SizedBox(width: TechSpace.md),
                            Expanded(
                              flex: 2,
                              child: TechButton(
                                onPressed: (_pendingTests.isEmpty || _addingTests) ? null : _addSelectedTests,
                                loading: _addingTests,
                                compact: true,
                                label: _pendingTests.isEmpty
                                    ? 'Select tests to add'
                                    : 'Add ${_pendingTests.length} · ₹${_inr(selectedTotal)}',
                              ),
                            ),
                          ]),
                        ],
                      );
                    },
                  ),
                ],
              ],
            ),
          ),

          SizedBox(key: _rxCardKey, height: 14),

          // ── Prescription / Document ─────────────────────────
          // Shown only when the booking requires a prescription OR when
          // documents have already been uploaded (to avoid hiding existing
          // uploads).
          if (_anyDocRequired || _docUploads.isNotEmpty || _failed.contains('docs')) _SectionCard(
            title: 'Prescription / Document',
            icon: Icons.description_outlined,
            badge: _anyDocRequired ? 'REQUIRED' : null,
            child: _docsLoading
                ? const TechDocsSkeleton()
                : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (_failed.contains('docs')) ...[
                TechRetryBanner(
                  message: "We couldn't load the prescriptions. Some may already be uploaded.",
                  onRetry: () => _retry(const ['docs']),
                ),
                const SizedBox(height: TechSpace.md),
              ],
              TechBanner(
                tone: _anyDocRequired ? TechTone.warning : TechTone.info,
                message: _anyDocRequired
                    ? 'A doctor\'s prescription is required — mandatory for every patient whose test needs one. Upload and verify each before collecting samples.'
                    : 'Upload prescription if provided by the customer.',
              ),
              const SizedBox(height: TechSpace.lg),

              // One section per patient in this visit (primary + any family
              // members). Each prescription is fetched already tagged with
              // patient_id (see _loadDocs), so filtering here shows only that
              // patient's own document(s) — never another member's by mistake.
              // Upload is available for EVERY patient (not just primary) —
              // attributed to that patient's own booking_id/patient_id, the
              // same pattern the customer app already uses successfully for
              // family bookings (see savePrescription's bookingId/patientId
              // params — it was never primary-only server-side).
              ..._visitPatients.map((patient) {
                final pid          = patient['id'] as int?;
                final patientBookingId = patient['bookingId'] as int?;
                final pname        = patient['name'] as String;
                final needsDoc     = _patientDocRequired[pid] == true;
                final patientDocs  = _docUploads.where((d) => d.patientId == pid).toList();
                final canUpload    = pid != null && patientBookingId != null;
                debugPrint('[render] patient=$pname (id=$pid) docs=${patientDocs.length} needsDoc=$needsDoc');
                return Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Name gets the row to itself (bar Verify) so it's never cut;
                      // the status chips sit on the line below.
                      Row(children: [
                        Expanded(
                          child: Text(pname, style: TechText.cardTitle),
                        ),
                        // Verify this patient's prescription on its own.
                        if (patientDocs.any((d) => d.docId != null && !d.isVerified))
                          TextButton.icon(
                            onPressed: () => _markDocsVerified(only: patientDocs),
                            icon: const Icon(Icons.verified_outlined, size: 18),
                            label: const Text('Verify'),
                            style: TextButton.styleFrom(
                              foregroundColor: TechColors.brand,
                              visualDensity: VisualDensity.compact,
                            ),
                          )
                        else if (patientDocs.isNotEmpty && patientDocs.every((d) => d.isVerified))
                          const TechStatusChip(label: 'Verified', icon: Icons.verified_rounded, tone: TechTone.success),
                      ]),
                      if ((needsDoc && patientDocs.isEmpty) || patientDocs.any((d) => d.byCustomer)) ...[
                        const SizedBox(height: TechSpace.xs),
                        Wrap(spacing: TechSpace.sm, runSpacing: 4, children: [
                          if (needsDoc && patientDocs.isEmpty)
                            const TechStatusChip(label: 'REQUIRED', tone: TechTone.warning),
                          // The customer attached a prescription at booking.
                          if (patientDocs.any((d) => d.byCustomer))
                            const TechStatusChip(
                              label: 'Uploaded by customer',
                              icon: Icons.person_outline_rounded,
                              tone: TechTone.success,
                            ),
                        ]),
                      ],
                      const SizedBox(height: TechSpace.sm),
                      if (patientDocs.isEmpty)
                        canUpload
                            ? Material(
                                color: TechColors.brandSurface,
                                shape: RoundedRectangleBorder(
                                  borderRadius: TechRadius.mdAll,
                                  side: BorderSide(color: TechColors.brand.withValues(alpha: 0.35), width: 1.2),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                onTap: _docIsPicking
                                    ? null
                                    : () => _showDocSourcePicker(
                                        targetBookingId: patientBookingId, targetPatientId: pid),
                                child: Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(vertical: 22),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      _docIsPicking
                                          ? const SizedBox(
                                              width: 24, height: 24,
                                              child: CircularProgressIndicator(
                                                  strokeWidth: 2, color: AppColors.brandGreen))
                                          : const Icon(Icons.upload_file_outlined,
                                              size: 28, color: AppColors.brandGreen),
                                      const SizedBox(height: 8),
                                      Text(
                                        _docIsPicking ? 'Picking…' : 'Tap to upload prescription',
                                        style: const TextStyle(
                                            fontSize: 13, fontWeight: FontWeight.w600, color: TechColors.brand),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        'Up to $_docMaxFiles images · JPG or PNG',
                                        style: TechText.caption,
                                      ),
                                    ],
                                  ),
                                ),
                                ),
                              )
                            : Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(vertical: 16),
                                decoration: BoxDecoration(
                                  color: TechColors.surfaceMuted,
                                  borderRadius: TechRadius.mdAll,
                                  border: Border.all(color: AppColors.divider),
                                ),
                                child: const Center(
                                  child: Text('No Prescription Uploaded',
                                      style: TextStyle(
                                          fontSize: 12, color: AppColors.textHint, fontStyle: FontStyle.italic)),
                                ),
                              )
                      else
                        SizedBox(
                          height: 104,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: patientDocs.length +
                                (canUpload && patientDocs.length < _docMaxFiles ? 1 : 0),
                            separatorBuilder: (_, __) => const SizedBox(width: 8),
                            itemBuilder: (_, i) {
                              if (i == patientDocs.length) {
                                return _DocAddMoreTile(
                                  onTap: _docIsPicking
                                      ? null
                                      : () => _showDocSourcePicker(
                                          targetBookingId: patientBookingId!, targetPatientId: pid!),
                                );
                              }
                              final doc = patientDocs[i];
                              return _DocThumbnailCard(
                                doc: doc,
                                onView: () => _viewDocImage(doc),
                                onDelete: () => _deleteDocImage(doc),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                );
              }),

              if (_docUploads.isNotEmpty && !_docVerified) ...[
                const SizedBox(height: TechSpace.sm),
                TechButton(
                  onPressed: () => _markDocsVerified(),
                  icon: Icons.verified_outlined,
                  label: _visitPatients.length > 1 ? 'Verify all prescriptions' : 'Mark as Verified',
                ),
              ],
              if (_docVerified) ...[
                const SizedBox(height: TechSpace.xs),
                const TechBanner(tone: TechTone.success, message: 'All documents verified'),
              ],
            ]),
          ),

          // ── Billing Summary ──────────────────────────────
          const SizedBox(height: 14),
          _billingSummaryCard(),
          const SizedBox(height: 14),

          // ── Collect Payment ──────────────────────────────
          if (!_isCompleted)
            _SectionCard(
              title: 'Collect Payment',
              icon: Icons.payment_outlined,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                const SizedBox(height: TechSpace.md),

                // Charges added on site — charge packages, plus any charge typed
                // in with an older app version — already inside each booking's
                // amount due (see the Billing Summary above).
                ...() {
                  final editable = _canEditAdditionalCharge;
                  final typed = _additionalChargeTargets
                      .map((t) => (target: t, amount: _typedChargeFor(t.bookingId, t.amount)))
                      .where((t) => t.amount > 0)
                      .toList();
                  if (_chargePackages.isEmpty && typed.isEmpty && !editable) return <Widget>[];
                  final showMember = _linkedPatients.isNotEmpty;
                  return [
                    ..._chargePackages.map<Widget>((c) => _ChargeCard(
                      title:  c['name'] as String? ?? 'Charge package',
                      member: showMember ? _memberNameFor((c['bookingId'] as num?)?.toInt()) : null,
                      reason: c['reason'] as String?,
                      amount: (c['price'] as num?)?.toDouble() ?? 0.0,
                      onRemove: editable && !_savingAdditionalCharge ? () => _removeChargePackage(c) : null,
                    )),
                    ...typed.map<Widget>((t) => _ChargeCard(
                      title:  'Additional charge',
                      member: showMember ? t.target.name : null,
                      reason: t.target.reason,
                      amount: t.amount,
                      onRemove: editable && !_savingAdditionalCharge
                          ? () => _removeTypedCharge(t.target.bookingId, t.amount)
                          : null,
                    )),
                    if (editable)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _savingAdditionalCharge ? null : _addChargePackages,
                          icon: _savingAdditionalCharge
                              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.add_rounded, size: 18),
                          label: const Text('Add charge package',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                          style: TextButton.styleFrom(
                            foregroundColor: TechColors.brand,
                            minimumSize: const Size(48, TechSize.minTouch),
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                  ];
                }(),

                // Discount for the whole visit (after arrival, while something is due).
                if (_showDiscountCard) ...[
                  _discountCard(),
                  const SizedBox(height: 8),
                ],

                // Family visit, 2+ members owing: one "Collect Payment" button
                // that asks how they want to pay (_startPayment). Once they
                // chose individual payments, the per-member buttons below are
                // shown instead, with a link back to a single payment.
                ...() {
                  final members     = _unpaidMembers;
                  final totalUnpaid = members.length;
                  if (totalUnpaid < 2) return <Widget>[];
                  final totalAmount = _unpaidTotal;
                  if (_familyPayMode == 'individual') {
                    return [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _isProcessingPayment ? null : () {
                            setState(() => _familyPayMode = 'combined');
                            _collectAllPayment();
                          },
                          icon: const Icon(Icons.payments_outlined, size: 16),
                          label: Text('Pay together instead · ₹${_inr(totalAmount)}',
                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                          style: TextButton.styleFrom(
                            foregroundColor: TechColors.brand,
                            minimumSize: const Size(48, TechSize.minTouch),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                    ];
                  }
                  return [
                    TechButton(
                      onPressed: _isProcessingPayment ? null : () => _startPayment(),
                      loading: _isProcessingPayment,
                      icon: Icons.payments_outlined,
                      label: 'Collect Payment · ₹${_inr(totalAmount)} · $totalUnpaid members',
                    ),
                  ];
                }(),

                // Per-member buttons — shown when exactly one booking is unpaid,
                // or for a family that chose individual payments (any order).
                // A family that hasn't chosen yet gets the single "Collect
                // Payment" button above instead.
                ...() {
                  final parentUnpaid   = !_paymentDone && _amountDue > 0;
                  final unpaidSiblings = _linkedPatients.where((c) {
                    final sibId = (c['booking_id'] as num?)?.toInt();
                    final due   = double.tryParse(c['amount_due']?.toString() ?? '0') ?? 0.0;
                    return sibId != null && due > 0;
                  }).toList();
                  if ((parentUnpaid ? 1 : 0) + unpaidSiblings.length >= 2 &&
                      _familyPayMode != 'individual') return <Widget>[];

                  final widgets = <Widget>[];

                  if (parentUnpaid) {
                    widgets.add(TechButton(
                      onPressed: _isProcessingPayment ? null : () => _collectPayment(onDone: null),
                      loading: _isProcessingPayment,
                      icon: Icons.payment_outlined,
                      label: 'Collect ₹${_inr(_amountDue)} · ${widget.booking.customerName}',
                    ));
                  }

                  for (final c in unpaidSiblings) {
                    final sibId = (c['booking_id'] as num?)!.toInt();
                    final due   = double.tryParse(c['amount_due']?.toString() ?? '0') ?? 0.0;
                    final mName = c['patient_name'] as String? ?? 'Visit Member';
                    widgets.add(Padding(
                      padding: EdgeInsets.only(top: widgets.isEmpty ? 0 : TechSpace.sm),
                      child: TechButton(
                        onPressed: () => _collectVisitMemberPayment(
                          siblingBookingId: sibId,
                          amountDue: due,
                          patientName: mName,
                        ),
                        icon: Icons.payment_outlined,
                        label: 'Collect ₹${_inr(due)} · $mName',
                      ),
                    ));
                  }

                  if (widgets.isEmpty && _paymentDone) {
                    // Was a disabled button; same message as a status row.
                    widgets.add(Container(
                      height: TechSize.buttonHeight,
                      decoration: const BoxDecoration(
                        color: TechColors.brandSurface,
                        borderRadius: TechRadius.mdAll,
                      ),
                      // "Paid" only once the bill is known.
                      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                        if (_billReady) ...const [
                          Icon(Icons.check_circle_rounded, size: 20, color: TechColors.brand),
                          SizedBox(width: 8),
                        ],
                        Text(_billReady ? 'Booking Paid ✓' : _billFailed ? 'Bill not loaded' : 'Loading bill…',
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: TechColors.brand)),
                      ]),
                    ));
                  }

                  return widgets;
                }(),

                // Refresh row
                const SizedBox(height: TechSpace.xs),
                Center(
                  child: TextButton.icon(
                    onPressed: _refreshingPayment ? null : _refreshPaymentStatus,
                    icon: _refreshingPayment
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('Refresh payment status'),
                    style: TextButton.styleFrom(
                      foregroundColor: TechColors.textSecondary,
                      minimumSize: const Size(48, TechSize.minTouch),
                      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ]),
            ),
        ],
      ),
        ),   // RefreshIndicator
        ),
      ),

      bottomNavigationBar: Container(
              padding: EdgeInsets.fromLTRB(TechSpace.lg, TechSpace.md, TechSpace.lg,
                  MediaQuery.of(context).padding.bottom + TechSpace.md),
              decoration: const BoxDecoration(
                color: Colors.white,
                border: Border(top: BorderSide(color: TechColors.border)),
                boxShadow: [BoxShadow(color: Color(0x0F000000), blurRadius: 12, offset: Offset(0, -2))],
              ),
              // Main action of the screen: the same next step as the Journey
              // Status card's button (_currentAction), with the same checks
              // and dialogs. Everything on this screen already saves as it
              // happens, so there is no separate "save". After Handed to Lab
              // it reads "Done" and returns to the Dashboard.
              child: Center(
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: !_isCompleted && _startLocked
                      // Booked for a later day: shown dimmed (disabled).
                      ? TechButton(
                          icon: Icons.event_rounded,
                          onPressed: null,
                          label: shortDayLabel(widget.booking.date) == 'tomorrow'
                              ? 'Journey starts tomorrow'
                              : 'Journey starts on ${shortDayLabel(widget.booking.date)}',
                        )
                      : TechButton(
                    icon: _isCompleted || _currentAction == null
                        ? Icons.check_rounded
                        : Icons.arrow_forward_rounded,
                    onPressed: _isCompleted ? _exitScreen : (_currentAction?.onTap ?? _exitScreen),
                    label: _isCompleted ? 'Done' : (_currentAction?.label ?? 'Done'),
                  ),
                ),
              ),
            ),
      ),   // Scaffold
      ),   // TechThemeScope
    );     // PopScope
  }

  // Top of the screen: who, when, where and the current status at a glance.
  // Display only — the same booking fields the Customer Details card shows.
  Widget _bookingHeaderCard(_JourneyStep currentStep) {
    final b = widget.booking;
    final name = b.customerName;
    final isHome = b.mode == 'Home Collection';
    final address = [b.address, b.city, b.pincode].where((s) => s.isNotEmpty).join(', ');
    final notes = b.collectionNotes?.trim() ?? '';

    Widget fact(IconData icon, String label, String value, {int maxLines = 2}) => Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: const BoxDecoration(
              color: TechColors.surfaceMuted,
              borderRadius: TechRadius.mdAll,
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(icon, size: 14, color: TechColors.textHint),
                const SizedBox(width: 4),
                Text(label, style: TechText.caption),
              ]),
              const SizedBox(height: 4),
              Text(value,
                  maxLines: maxLines,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                      color: TechColors.textPrimary)),
            ]),
          ),
        );

    return Container(
      padding: const EdgeInsets.all(TechSpace.lg),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: TechRadius.lgAll,
        border: Border.all(color: TechColors.border),
        boxShadow: const [BoxShadow(color: Color(0x0A000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          CircleAvatar(
            radius: 24,
            backgroundColor: TechColors.brandSurface,
            child: Text(name.isNotEmpty ? name[0].toUpperCase() : '?',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: TechColors.brand)),
          ),
          const SizedBox(width: TechSpace.md),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700,
                      color: TechColors.textPrimary, letterSpacing: -0.2)),
              const SizedBox(height: 2),
              Text('+91 ${b.customerPhone}', style: TechText.bodySecondary),
              const SizedBox(height: TechSpace.sm),
              Wrap(spacing: 6, runSpacing: 6, children: [
                // Current journey step, in that step's own colour.
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: currentStep.color.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(currentStep.icon, size: 14, color: currentStep.color),
                    const SizedBox(width: 4),
                    Text(currentStep.label,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: currentStep.color)),
                  ]),
                ),
                if (b.isVip)
                  const TechStatusChip(label: 'VIP Customer', icon: Icons.star_rounded, tone: TechTone.warning),
              ]),
            ]),
          ),
          // Main patient's sample photo — from Collection Started on.
          if (_showCollectionChecklist) ...[
            const SizedBox(width: TechSpace.sm),
            _proofPhotoTile(bookingId: int.tryParse(b.id), name: name, size: 72),
          ],
        ]),
        const SizedBox(height: TechSpace.lg),
        Row(children: [
          fact(Icons.event_outlined, 'Date', _formatDate(b.date)),
          const SizedBox(width: TechSpace.sm),
          fact(Icons.schedule_outlined, 'Slot', b.timeSlot),
        ]),
        // Address + notes (moved here from the old Customer Details card).
        if (address.isNotEmpty) ...[
          const SizedBox(height: TechSpace.sm),
          Row(children: [
            fact(isHome ? Icons.location_on_outlined : Icons.local_hospital_outlined, 'Address', address,
                maxLines: 3),
          ]),
        ],
        if (notes.isNotEmpty) ...[
          const SizedBox(height: TechSpace.sm),
          Row(children: [fact(Icons.notes_outlined, 'Notes', notes, maxLines: 4)]),
        ],
      ]),
    );
  }

  // ── Sample collection photo tile ──────────────────────────────────────────
  // Optional real-time proof photo, one per patient in this visit. Shown next
  // to that patient's name: the main patient in the header card, each visit
  // member in their own Visit Members card. Keyed to the patient's own
  // booking_id via _proofUrlByBookingId, so one patient's photo is never shown
  // for another. Does not gate any booking status transition.
  //
  //   no photo   → orange-bordered "Take" box (tap again while busy = cancel)
  //   has photo  → thumbnail (tap = view), ✕ remove, "Retake" link below
  Widget _proofPhotoTile({required int? bookingId, required String name, double size = 72}) {
    // isCapturing must never be true for "no id": that left a box spinning on
    // "Opening camera…" forever with its tap disabled.
    final proofUrl    = bookingId != null ? _proofUrlByBookingId[bookingId] : null;
    final isCapturing = bookingId != null && _capturingProofBookingId == bookingId;
    final canCapture  = bookingId != null;
    final small       = size < 64;

    if (_collectionProofLoading) {
      return Container(
        width: size,
        height: size,
        decoration: const BoxDecoration(color: TechColors.surfaceMuted, borderRadius: TechRadius.mdAll),
        alignment: Alignment.center,
        child: const SizedBox(width: 18, height: 18,
            child: CircularProgressIndicator(strokeWidth: 2, color: TechColors.brand)),
      );
    }

    if (proofUrl == null) {
      final label = !isCapturing
          ? 'Take'
          : switch (_proofStep) {
              _ProofStep.camera    => 'Cancel',
              _ProofStep.uploading => 'Cancel',
              _ProofStep.saving    => 'Saving…',
            };
      final take = Semantics(
        button: true,
        label: 'Take sample photo for $name',
        child: Material(
          color: TechColors.warningSurface,
          shape: RoundedRectangleBorder(
            borderRadius: TechRadius.mdAll,
            side: BorderSide(color: TechColors.warning.withValues(alpha: 0.6), width: 1.4),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            // While busy, a tap cancels (camera or upload step) — see
            // _cancelProofCapture.
            onTap: !canCapture
                ? null
                : isCapturing
                    ? (_proofStep == _ProofStep.saving ? null : _cancelProofCapture)
                    : (_capturingProofBookingId != null
                        ? null // another patient's photo is in progress
                        : () => _captureAndUploadCollectionProof(bookingId: bookingId)),
            child: SizedBox(
              width: size,
              height: size,
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                isCapturing
                    ? const SizedBox(width: 20, height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2.2, color: TechColors.brand))
                    : Icon(Icons.camera_alt_outlined, size: small ? 20 : 24, color: TechColors.brand),
                const SizedBox(height: 3),
                Text(label,
                    style: TextStyle(fontSize: small ? 10.5 : 11.5, fontWeight: FontWeight.w700,
                        color: TechColors.textPrimary)),
              ]),
            ),
          ),
        ),
      );
      if (isCapturing || !_failed.contains('proof$bookingId')) return take;
      // There may be a photo already: a photo can still be taken, or looked
      // for again.
      return Column(mainAxisSize: MainAxisSize.min, children: [
        take,
        Semantics(
          button: true,
          label: "Couldn't load the photo of $name. Retry",
          excludeSemantics: true,
          child: InkWell(
            borderRadius: TechRadius.smAll,
            onTap: () {
              setState(() => _failed.remove('proof$bookingId'));
              _loadProof(bookingId!);
            },
            child: SizedBox(
              width: size,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text('Not loaded\nRetry',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: small ? 10.5 : 11.5, fontWeight: FontWeight.w700,
                        color: TechColors.brand)),
              ),
            ),
          ),
        ),
      ]);
    }

    // Thumbnail with a ✕ to remove — hidden once the visit is OTP-verified
    // (the server also refuses then) and while any photo is busy.
    final canEdit = !_isFinalized && canCapture &&
        _capturingProofBookingId == null && _removingProofBookingId == null;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Stack(clipBehavior: Clip.none, children: [
        GestureDetector(
          onTap: () => _viewCollectionProofImage(proofUrl),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              borderRadius: TechRadius.mdAll,
              border: Border.all(color: TechColors.brand.withValues(alpha: 0.5), width: 1.4),
            ),
            child: ClipRRect(
              borderRadius: TechRadius.mdAll,
              child: (_removingProofBookingId == bookingId || isCapturing)
                  ? const Center(child: SizedBox(width: 20, height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)))
                  : Image.network(
                      proofUrl,
                      fit: BoxFit.cover,
                      loadingBuilder: (_, child, progress) => progress == null
                          ? child
                          : const Center(child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)),
                      errorBuilder: (_, __, ___) => const Icon(Icons.broken_image, color: AppColors.textHint),
                    ),
            ),
          ),
        ),
        if (canEdit)
          Positioned(
            top: -6, right: -6,
            child: Semantics(
              button: true,
              label: 'Remove photo for $name',
              child: GestureDetector(
                onTap: () => _confirmRemoveCollectionProof(bookingId: bookingId, patientName: name),
                child: Container(
                  width: 24, height: 24,
                  decoration: BoxDecoration(
                    color: TechColors.error,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2),
                  ),
                  child: const Icon(Icons.close_rounded, size: 13, color: Colors.white),
                ),
              ),
            ),
          ),
      ]),
      if (canEdit)
        InkWell(
          borderRadius: TechRadius.smAll,
          onTap: () => _captureAndUploadCollectionProof(bookingId: bookingId),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.refresh_rounded, size: 14, color: TechColors.brand),
              const SizedBox(width: 2),
              Text('Retake',
                  style: TextStyle(fontSize: small ? 11 : 12, fontWeight: FontWeight.w700,
                      color: TechColors.brand)),
            ]),
          ),
        ),
    ]);
  }

  String _formatDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    const days = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    return '${days[d.weekday - 1]}, ${d.day} ${months[d.month]} ${d.year}';
  }
}

// ─── Reusable widgets ─────────────────────────────────────────────────────────

class _SectionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Widget child;
  final String? badge;
  final Widget? trailing; // small action at the right of the title (e.g. "+ Add")
  const _SectionCard({required this.title, required this.icon, required this.child, this.badge, this.trailing});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(TechSpace.lg),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: TechRadius.lgAll,
          border: Border.all(color: TechColors.border),
          boxShadow: const [
            BoxShadow(color: Color(0x0A000000), blurRadius: 8, offset: Offset(0, 2)),
          ],
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            TechIconBadge(icon: icon, size: 32),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: TechText.sectionTitle)),
            if (badge != null) ...[
              const SizedBox(width: 8),
              TechStatusChip(label: badge!, tone: TechTone.warning),
            ],
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
          ]),
          const SizedBox(height: TechSpace.lg),
          child,
        ]),
      );
}

// Small pill action for a section header ("+ Add", "+ Add member").
// onTap null → locked look (lock icon, greyed).
class _HeaderAction extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  const _HeaderAction({required this.label, required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final color = enabled ? TechColors.brand : TechColors.textHint;
    return Material(
      color: enabled ? TechColors.brandSurface : TechColors.surfaceMuted,
      shape: StadiumBorder(
        side: BorderSide(color: enabled ? AppColors.brandGreenLight : TechColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(enabled ? icon : Icons.lock_outline_rounded, size: 16, color: color),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: color)),
            ]),
          ),
        ),
      ),
    );
  }
}

// One compact test/package row, used for the main patient's list and for
// each visit member. From "Collection Started" the leading icon becomes the
// collected/pending toggle.
class _CompactTestRow extends StatelessWidget {
  final String name;
  final String price;
  final bool isPackage;
  final bool showChecklist;
  final bool collected;
  final VoidCallback? onToggle;
  final VoidCallback? onRemove; // null → no ✕ (e.g. finalized)
  const _CompactTestRow({
    required this.name,
    required this.price,
    required this.isPackage,
    required this.showChecklist,
    required this.collected,
    required this.onToggle,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final Widget leading = showChecklist
        ? InkResponse(
            onTap: onToggle,
            radius: 22,
            child: Tooltip(
              message: collected ? 'Mark pending' : 'Mark collected',
              child: SizedBox(
                width: 36,
                height: 40,
                child: Icon(
                  collected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                  size: 22,
                  color: collected ? TechColors.brand : TechColors.textHint,
                ),
              ),
            ),
          )
        : SizedBox(
            width: 36,
            height: 40,
            child: Icon(isPackage ? Icons.inventory_2_outlined : Icons.science_outlined,
                size: 18, color: isPackage ? TechColors.brand : TechColors.textHint),
          );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(children: [
        leading,
        const SizedBox(width: 4),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                      color: TechColors.textPrimary, height: 1.3)),
              if (isPackage || (showChecklist && collected))
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    [if (isPackage) 'Package', if (showChecklist && collected) 'Collected'].join(' · '),
                    style: TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w600,
                        color: showChecklist && collected ? TechColors.brand : TechColors.textSecondary),
                  ),
                ),
            ]),
          ),
        ),
        const SizedBox(width: 8),
        Text('₹$price',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
        if (onRemove != null)
          IconButton(
            onPressed: onRemove,
            tooltip: 'Remove test',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded, size: 18, color: TechColors.textHint),
          )
        else
          const SizedBox(width: 10),
      ]),
    );
  }
}

// Category filter chip for the technician Add Test panels.
class _TechCategoryChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _TechCategoryChip({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? TechColors.brand : Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: selected ? TechColors.brand : TechColors.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: selected ? Colors.white : TechColors.textSecondary,
            ),
          ),
        ),
      );
}

// Compact pick row for the Add Test search results (round icon, name, price).
class _PickTestRow extends StatelessWidget {
  final String name;
  final String price;
  final bool isPackage;
  final bool selected;
  final VoidCallback? onTap;
  final bool needsDoc;
  final TestModel? infoTest;
  final String? testCode;
  final String reportStatus;
  final int? paramCount;
  final bool disabled;
  final String? disabledReason;

  const _PickTestRow({
    required this.name,
    required this.price,
    required this.isPackage,
    required this.selected,
    required this.onTap,
    this.needsDoc = false,
    this.infoTest,
    this.testCode,
    this.reportStatus = '',
    this.paramCount,
    this.disabled = false,
    this.disabledReason,
  });

  @override
  Widget build(BuildContext context) => Material(
        color: disabled ? const Color(0xFFF5F5F5) : selected ? TechColors.brandSurface : Colors.white,
        child: InkWell(
          onTap: disabled ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                  size: 22,
                  color: disabled
                      ? TechColors.textHint.withValues(alpha: 0.4)
                      : selected ? TechColors.brand : TechColors.textHint,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text.rich(TextSpan(children: [
                    TextSpan(text: name,
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                            color: TechColors.textPrimary, height: 1.3)),
                    if (testCode != null && testCode!.isNotEmpty) ...[
                      const TextSpan(text: ' '),
                      TextSpan(
                        text: '($testCode)',
                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w400,
                            color: TechColors.textSecondary),
                      ),
                    ],
                  ])),
                  const SizedBox(height: 2),
                  Row(children: [
                    if (paramCount != null && paramCount! > 0) ...[
                      // Flexible must be the Row's direct child — inside the
                      // GestureDetector it throws (grey box in release).
                      Flexible(child: GestureDetector(
                        onTap: infoTest == null ? null : () => showModalBottomSheet(
                          context: context,
                          isScrollControlled: true,
                          backgroundColor: Colors.transparent,
                          builder: (_) => TestDetailSheet(
                            test: infoTest!,
                            inCart: selected,
                            onToggleCart: onTap ?? () {},
                          ),
                        ),
                        child: Text(
                          '$paramCount parameter${paramCount! > 1 ? "s" : ""}',
                          style: TextStyle(
                            fontSize: 11,
                            color: infoTest != null ? TechColors.brand : TechColors.textSecondary,
                            fontWeight: infoTest != null ? FontWeight.w600 : FontWeight.normal,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      )),
                      if (reportStatus.isNotEmpty)
                        const Text(' | ', style: TextStyle(fontSize: 11, color: TechColors.textSecondary)),
                    ],
                    if (reportStatus.isNotEmpty)
                      Flexible(child: Text('Report within $reportStatus',
                          style: const TextStyle(fontSize: 11, color: TechColors.textSecondary),
                          overflow: TextOverflow.ellipsis)),
                  ]),
                  if (isPackage)
                    const Text('Package',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: TechColors.brand)),
                  if (needsDoc)
                    const Text('⚠ Prescription needed',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFFE65100))),
                  if (disabled && disabledReason != null)
                    Text(disabledReason!,
                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: TechColors.textHint)),
                ]),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('₹$price',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
                  if (infoTest != null && infoTest!.hasOffer) ...[
                    Text('₹${infoTest!.originalPrice.toInt()}',
                        style: const TextStyle(fontSize: 11, color: TechColors.textHint, decoration: TextDecoration.lineThrough)),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: const Color(0xFFE65100).withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text('${(infoTest!.offerPercent ?? 0).toInt()}% OFF',
                          style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFFE65100))),
                    ),
                  ],
                ],
              ),
            ]),
          ),
        ),
      );
}

// Thin-bordered box that stacks rows with dividers between them.
class _DividedList extends StatelessWidget {
  final List<Widget> children;
  const _DividedList({required this.children});

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: TechRadius.mdAll,
          border: Border.all(color: TechColors.border),
        ),
        padding: const EdgeInsets.only(left: 4),
        child: Column(children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const Divider(height: 1, color: TechColors.border),
            children[i],
          ],
        ]),
      );
}

// ─── Payment Method Chip ──────────────────────────────────────────────────────

class _PaymentMethodChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  const _PaymentMethodChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: Material(
          color: selected ? TechColors.brandSurface : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: TechRadius.mdAll,
            side: BorderSide(
              color: selected ? TechColors.brand : TechColors.border,
              width: selected ? 1.6 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 24, color: selected ? TechColors.brand : TechColors.textSecondary),
                  const SizedBox(height: 6),
                  Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: selected ? TechColors.brand : TechColors.textSecondary)),
                ],
              ),
            ),
          ),
        ),
      );
}

/// A small bold label above a field in technician sheets and dialogs.
class _SheetFieldLabel extends StatelessWidget {
  final String text;
  const _SheetFieldLabel(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: TechSpace.sm - 2),
        child: Text(text,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                color: TechColors.textPrimary)),
      );
}

// One charge on the visit (a charge package, or an older typed charge):
// name, whose booking it is on (family visits), optional reason, amount and
// a remove button while charges can still change.
class _ChargeCard extends StatelessWidget {
  final String title;
  final String? member;
  final String? reason;
  final double amount;
  final VoidCallback? onRemove;
  const _ChargeCard({required this.title, this.member, this.reason, required this.amount, this.onRemove});

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: TechSpace.sm),
        padding: EdgeInsets.fromLTRB(TechSpace.md, 10, onRemove != null ? 4 : TechSpace.md, 10),
        decoration: const BoxDecoration(
          color: TechColors.warningSurface,
          borderRadius: TechRadius.mdAll,
        ),
        child: Row(children: [
          const TechIconBadge(icon: Icons.receipt_long_outlined, tone: TechTone.warning, size: 32),
          const SizedBox(width: TechSpace.md),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(member != null ? '$title · $member' : title,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                    color: TechColors.textPrimary)),
            if ((reason ?? '').isNotEmpty)
              Text(reason!, style: TechText.caption),
          ])),
          const SizedBox(width: TechSpace.sm),
          Text('₹${_inr(amount)}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
          if (onRemove != null)
            IconButton(
              onPressed: onRemove,
              icon: const Icon(Icons.close_rounded, size: 20),
              color: TechColors.textSecondary,
              tooltip: 'Remove charge',
            ),
        ]),
      );
}

// "Add charge package" sheet: search the catalogue, tick one or more
// products, add an optional reason. Returns the chosen product ids and the
// reason; prices shown are the server's, which it charges again on save.
class _ChargePackageSheet extends StatefulWidget {
  final List<Map<String, dynamic>> packages;
  final String patientName;
  const _ChargePackageSheet({required this.packages, required this.patientName});

  @override
  State<_ChargePackageSheet> createState() => _ChargePackageSheetState();
}

class _ChargePackageSheetState extends State<_ChargePackageSheet> {
  final _searchCtrl = TextEditingController();
  final _reasonCtrl = TextEditingController();
  final Set<int> _selected = {};
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    _reasonCtrl.dispose();
    super.dispose();
  }

  int _idOf(Map<String, dynamic> p) => (p['productId'] as num).toInt();
  double _priceOf(Map<String, dynamic> p) => (p['price'] as num?)?.toDouble() ?? 0.0;

  @override
  Widget build(BuildContext context) {
    final q = _query.toLowerCase();
    final shown = q.isEmpty
        ? widget.packages
        : widget.packages.where((p) =>
            (p['name'] as String? ?? '').toLowerCase().contains(q) ||
            (p['category'] as String? ?? '').toLowerCase().contains(q)).toList();
    final selectedTotal = widget.packages
        .where((p) => _selected.contains(_idOf(p)))
        .fold(0.0, (s, p) => s + _priceOf(p));
    final mq = MediaQuery.of(context);

    return TechThemeScope(
      child: Padding(
        padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
            child: Container(
              height: mq.size.height * 0.8,
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: TechRadius.sheetTop,
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: TechSpace.gutter),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const TechSheetHandleBar(),
                    const Text('Add charge package', textAlign: TextAlign.center, style: TechText.sheetTitle),
                    const SizedBox(height: 4),
                    Text(widget.patientName, textAlign: TextAlign.center, style: TechText.bodySecondary),
                    const SizedBox(height: TechSpace.lg),
                    TextField(
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _query = v.trim()),
                      decoration: const InputDecoration(
                        hintText: 'Search packages',
                        prefixIcon: Icon(Icons.search_rounded, size: 20, color: TechColors.textHint),
                      ),
                    ),
                  ]),
                ),
                const SizedBox(height: TechSpace.sm),
                Expanded(
                  child: shown.isEmpty
                      ? const TechEmptyState(
                          icon: Icons.search_off_rounded,
                          title: 'No packages match your search',
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.symmetric(
                              horizontal: TechSpace.gutter - 4, vertical: TechSpace.xs),
                          itemCount: shown.length,
                          separatorBuilder: (_, __) => const SizedBox(height: TechSpace.xs),
                          itemBuilder: (_, i) {
                            final p  = shown[i];
                            final id = _idOf(p);
                            final checked = _selected.contains(id);
                            return Material(
                              color: checked ? TechColors.brandSurface : Colors.transparent,
                              borderRadius: TechRadius.mdAll,
                              child: CheckboxListTile(
                                value: checked,
                                onChanged: (v) => setState(() => v == true ? _selected.add(id) : _selected.remove(id)),
                                controlAffinity: ListTileControlAffinity.leading,
                                activeColor: TechColors.brand,
                                shape: const RoundedRectangleBorder(borderRadius: TechRadius.mdAll),
                                contentPadding: const EdgeInsets.symmetric(horizontal: TechSpace.xs),
                                title: Text(p['name'] as String? ?? 'Package',
                                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                                        color: TechColors.textPrimary)),
                                subtitle: (p['category'] as String?) != null
                                    ? Text(p['category'] as String, style: TechText.caption)
                                    : null,
                                secondary: Text('₹${_inr(_priceOf(p))}',
                                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                                        color: TechColors.textPrimary)),
                              ),
                            );
                          },
                        ),
                ),
                const Divider(),
                Padding(
                  padding: EdgeInsets.fromLTRB(TechSpace.gutter, TechSpace.md, TechSpace.gutter,
                      TechSpace.lg + (mq.viewInsets.bottom > 0 ? 0 : mq.padding.bottom)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    TextField(
                      controller: _reasonCtrl,
                      maxLength: 255,
                      maxLines: 2,
                      minLines: 1,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: const InputDecoration(
                        labelText: 'Reason (optional)',
                      ),
                    ),
                    const SizedBox(height: TechSpace.xs),
                    TechButton(
                      icon: _selected.isEmpty ? null : Icons.add_rounded,
                      label: _selected.isEmpty
                          ? 'Select packages'
                          : 'Add ${_selected.length} · ₹${_inr(selectedTotal)}',
                      onPressed: _selected.isEmpty
                          ? null
                          : () => Navigator.pop(context,
                              (productIds: _selected.toList(), reason: _reasonCtrl.text.trim())),
                    ),
                  ]),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

// "Add discount" sheet: a ₹ amount (up to what the visit owes) and a
// required reason. Returns them; the server checks the amount again.
class _DiscountSheet extends StatefulWidget {
  final double maxAmount;      // what the visit owes without a discount
  final double current;        // the discount already given (0 = none)
  final String? currentReason;
  final bool isFamily;
  const _DiscountSheet({required this.maxAmount, required this.current, this.currentReason, required this.isFamily});

  @override
  State<_DiscountSheet> createState() => _DiscountSheetState();
}

class _DiscountSheetState extends State<_DiscountSheet> {
  late final TextEditingController _amountCtrl = TextEditingController(
      text: widget.current > 0 ? _inr(widget.current) : '');
  late final TextEditingController _reasonCtrl = TextEditingController(text: widget.currentReason ?? '');

  @override
  void dispose() {
    _amountCtrl.dispose();
    _reasonCtrl.dispose();
    super.dispose();
  }

  double? get _amount => double.tryParse(_amountCtrl.text.trim());

  String? get _amountError {
    final a = _amount;
    if (_amountCtrl.text.trim().isEmpty) return null;
    if (a == null || a <= 0) return 'Enter an amount above ₹0';
    if (a > widget.maxAmount + 0.001) return 'Can\'t be more than the amount due (₹${_inr(widget.maxAmount)})';
    return null;
  }

  bool get _canApply =>
      _amount != null && _amountError == null && _reasonCtrl.text.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return TechThemeScope(
      child: Padding(
        padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
            child: Container(
              decoration: const BoxDecoration(color: Colors.white, borderRadius: TechRadius.sheetTop),
              padding: EdgeInsets.fromLTRB(TechSpace.gutter, 0, TechSpace.gutter,
                  TechSpace.lg + (mq.viewInsets.bottom > 0 ? 0 : mq.padding.bottom)),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const TechSheetHandleBar(),
                Text(widget.current > 0 ? 'Change discount' : 'Add discount',
                    textAlign: TextAlign.center, style: TechText.sheetTitle),
                const SizedBox(height: 4),
                Text(
                  'Amount due ₹${_inr(widget.maxAmount)}'
                  '${widget.isFamily ? ' · whole visit, shared by each member\'s due' : ''}',
                  textAlign: TextAlign.center,
                  style: TechText.bodySecondary,
                ),
                const SizedBox(height: TechSpace.lg),
                TextField(
                  controller: _amountCtrl,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}'))],
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: 'Discount amount',
                    prefixText: '₹ ',
                    errorText: _amountError,
                  ),
                ),
                const SizedBox(height: TechSpace.md),
                TextField(
                  controller: _reasonCtrl,
                  maxLength: 255,
                  maxLines: 2,
                  minLines: 1,
                  textCapitalization: TextCapitalization.sentences,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(labelText: 'Reason (required)'),
                ),
                const SizedBox(height: TechSpace.xs),
                TechButton(
                  icon: Icons.local_offer_outlined,
                  label: _canApply ? 'Apply discount · ₹${_inr(_amount!)}' : 'Apply discount',
                  onPressed: _canApply
                      ? () => Navigator.pop(context, (amount: _amount!, reason: _reasonCtrl.text.trim()))
                      : null,
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _BillRow extends StatelessWidget {
  final String label;
  final String value;
  final bool bold;
  final bool green;
  final bool sub;
  const _BillRow(this.label, this.value, {this.bold = false, this.green = false, this.sub = false});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Text(label, style: TextStyle(
              fontSize: sub ? 12.5 : 13,
              fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
              color: sub ? TechColors.textSecondary : TechColors.textPrimary))),
          const SizedBox(width: TechSpace.sm),
          Text(value, style: TextStyle(
              fontSize: bold ? 14 : (sub ? 12.5 : 13),
              fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
              color: green ? TechColors.brand : TechColors.textPrimary)),
        ],
      );
}

// ─── Complete Booking sheet widgets ───────────────────────────────────────────

// The app's brand green, shared with the customer app.
const Color _kCompleteBrand = AppColors.brandGreen;
const Color _kCompleteBrandSurface = AppColors.brandGreenSurface;

/// Primary section: amount due, member count, and the Collect Payment button.
class _CompletePaymentCard extends StatelessWidget {
  final bool allPaid;
  final String amountDue;
  final int memberCount;
  final String note;
  final VoidCallback? onCollect;

  const _CompletePaymentCard({
    required this.allPaid,
    required this.amountDue,
    required this.memberCount,
    required this.note,
    required this.onCollect,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: _kCompleteBrandSurface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(allPaid ? 'PAYMENT' : 'AMOUNT DUE',
                  style: const TextStyle(
                      fontSize: 11, fontWeight: FontWeight.w700,
                      letterSpacing: 0.8, color: _kCompleteBrand)),
              const Spacer(),
              if (!allPaid && memberCount > 0)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.people_alt_outlined, size: 14, color: _kCompleteBrand),
                    const SizedBox(width: 4),
                    Text('$memberCount ${memberCount == 1 ? 'member' : 'members'}',
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600,
                            color: _kCompleteBrand)),
                  ]),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (allPaid)
            const Row(children: [
              Icon(Icons.check_circle_rounded, size: 26, color: _kCompleteBrand),
              SizedBox(width: 8),
              Expanded(
                child: Text('Paid in full',
                    style: TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary)),
              ),
            ])
          else
            FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Text(amountDue,
                  style: const TextStyle(
                      fontSize: 28, fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary, letterSpacing: -0.5)),
            ),
          const SizedBox(height: 4),
          Text(note,
              style: const TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.35)),
          if (!allPaid) ...[
            const SizedBox(height: 16),
            SizedBox(
              height: 52,
              child: FilledButton.icon(
                onPressed: onCollect,
                icon: const Icon(Icons.payments_outlined, size: 20),
                label: const Text('Collect Payment'),
                style: FilledButton.styleFrom(
                  backgroundColor: _kCompleteBrand,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// A thin "OR" divider between the payment and no-payment paths.
class _OrSeparator extends StatelessWidget {
  const _OrSeparator();

  @override
  Widget build(BuildContext context) {
    return const Row(children: [
      Expanded(child: Divider(color: AppColors.divider, height: 1)),
      Padding(
        padding: EdgeInsets.symmetric(horizontal: 12),
        child: Text('OR',
            style: TextStyle(
                fontSize: 12, fontWeight: FontWeight.w600,
                letterSpacing: 1, color: AppColors.textHint)),
      ),
      Expanded(child: Divider(color: AppColors.divider, height: 1)),
    ]);
  }
}

/// OTP step once a payment has been made (no reason needed), or its done state.
class _CompleteOtpRow extends StatelessWidget {
  final bool done;
  final bool primary;
  final VoidCallback? onVerify;

  const _CompleteOtpRow({required this.done, required this.primary, required this.onVerify});

  @override
  Widget build(BuildContext context) {
    if (done) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          border: Border.all(color: AppColors.divider),
          borderRadius: BorderRadius.circular(14),
        ),
        child: const Row(children: [
          Icon(Icons.verified_rounded, size: 20, color: _kCompleteBrand),
          SizedBox(width: 10),
          Text('OTP verified',
              style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary)),
        ]),
      );
    }
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
    const label = Text('Verify OTP');
    const icon = Icon(Icons.lock_open_rounded, size: 20);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 52,
          // Filled when it is the only action left; outlined while a balance
          // is still due, so Collect Payment stays the primary action.
          child: primary
              ? FilledButton.icon(
                  onPressed: onVerify, icon: icon, label: label,
                  style: FilledButton.styleFrom(
                    backgroundColor: _kCompleteBrand,
                    foregroundColor: Colors.white,
                    shape: shape,
                    textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                )
              : OutlinedButton.icon(
                  onPressed: onVerify, icon: icon, label: label,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _kCompleteBrand,
                    side: const BorderSide(color: _kCompleteBrand, width: 1.2),
                    shape: shape,
                    textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                ),
        ),
        const SizedBox(height: 8),
        const Text('Ask the customer for the OTP sent to their phone.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
      ],
    );
  }
}

// ─── Document upload widgets ──────────────────────────────────────────────────

// "Self" / "Doctor" choice in the Add Visit Member review step (same choice
// as the customer checkout). 44px tall, reads as selected for screen readers.
class _ReferralChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  const _ReferralChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: 'Referred by $label',
        excludeSemantics: true,
        child: Material(
          color: selected ? TechColors.brand : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: selected ? TechColors.brand : AppColors.divider, width: 1.2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              height: 44,
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(selected ? Icons.check_rounded : icon,
                    size: 18, color: selected ? Colors.white : TechColors.textSecondary),
                const SizedBox(width: 6),
                Text(label,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: selected ? Colors.white : TechColors.textPrimary)),
              ]),
            ),
          ),
        ),
      );
}

class _DocThumbnailCard extends StatelessWidget {
  final _TechPresDoc doc;
  final VoidCallback onView;
  final VoidCallback onDelete;
  const _DocThumbnailCard({
    required this.doc,
    required this.onView,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onView,
        child: Stack(clipBehavior: Clip.none, children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.divider),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: doc.isUploading
                  ? const Center(child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen))
                  : doc.bytes != null
                      ? Image.memory(doc.bytes!, fit: BoxFit.cover)
                      : Image.network(
                          doc.url!,
                          fit: BoxFit.cover,
                          loadingBuilder: (_, child, progress) =>
                              progress == null ? child : const Center(child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)),
                          errorBuilder: (_, __, ___) => const Icon(Icons.broken_image, color: AppColors.textHint),
                        ),
            ),
          ),
          Positioned(
            top: -6,
            right: -6,
            child: GestureDetector(
              onTap: onDelete,
              child: Container(
                width: 22,
                height: 22,
                decoration: const BoxDecoration(
                    color: Color(0xFFD32F2F), shape: BoxShape.circle),
                child: const Icon(Icons.close_rounded, size: 13, color: Colors.white),
              ),
            ),
          ),
          Positioned(
            bottom: 6,
            right: 6,
            child: Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.45),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Icon(Icons.fullscreen_rounded, size: 14, color: Colors.white),
            ),
          ),
          // Verified by the technician.
          if (!doc.isUploading && doc.isVerified)
            Positioned(
              top: 6,
              left: 6,
              child: Container(
                width: 20,
                height: 20,
                decoration: const BoxDecoration(color: TechColors.brand, shape: BoxShape.circle),
                child: const Icon(Icons.check_rounded, size: 13, color: Colors.white),
              ),
            ),
          // Who added this image.
          if (!doc.isUploading && doc.uploadedBy != null)
            Positioned(
              bottom: 6,
              left: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: doc.byCustomer ? TechColors.info : TechColors.brand,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  doc.byCustomer ? 'Customer' : 'Phlebotomist',
                  style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.white),
                ),
              ),
            ),
        ]),
      );
}

class _DocAddMoreTile extends StatelessWidget {
  final VoidCallback? onTap;
  const _DocAddMoreTile({this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: Container(
          width: 96,
          height: 96,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.brandGreenLight, width: 1.5),
            color: AppColors.brandGreenSurface,
          ),
          child: const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(Icons.add_photo_alternate_outlined, size: 26, color: AppColors.brandGreen),
            SizedBox(height: 4),
            Text('Add more',
                style: TextStyle(
                    fontSize: 10,
                    color: AppColors.brandGreen,
                    fontWeight: FontWeight.w500)),
          ]),
        ),
      );
}

// ─── Full-screen document image viewer ───────────────────────────────────────

class _DocImageViewerPage extends StatefulWidget {
  final List<_TechPresDoc> images;
  final int initialIndex;
  const _DocImageViewerPage({required this.images, required this.initialIndex});

  @override
  State<_DocImageViewerPage> createState() => _DocImageViewerPageState();
}

class _DocImageViewerPageState extends State<_DocImageViewerPage> {
  late final PageController _pageCtrl;
  late int _current;

  @override
  void initState() {
    super.initState();
    _current = widget.initialIndex;
    _pageCtrl = PageController(initialPage: _current);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          title: Text(
            widget.images.length > 1
                ? 'Photo ${_current + 1} of ${widget.images.length}'
                : 'Photo',
            style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w500),
          ),
        ),
        body: Column(children: [
          Expanded(
            child: PageView.builder(
              controller: _pageCtrl,
              itemCount: widget.images.length,
              onPageChanged: (i) => setState(() => _current = i),
              itemBuilder: (_, i) {
                final doc = widget.images[i];
                return InteractiveViewer(
                  maxScale: 5.0,
                  child: Center(
                    child: doc.bytes != null
                        ? Image.memory(doc.bytes!, fit: BoxFit.contain)
                        : Image.network(
                            doc.url!,
                            fit: BoxFit.contain,
                            loadingBuilder: (_, child, progress) => progress == null
                                ? child
                                : const CircularProgressIndicator(color: Colors.white),
                            errorBuilder: (_, __, ___) => const Icon(
                                Icons.broken_image, color: Colors.white54, size: 48),
                          ),
                  ),
                );
              },
            ),
          ),
          if (widget.images.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 24, top: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(widget.images.length, (i) => AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: _current == i ? 16 : 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: _current == i ? Colors.white : Colors.white38,
                    borderRadius: BorderRadius.circular(3),
                  ),
                )),
              ),
            ),
        ]),
      );
}

// ─── Add Visit Member bottom sheet ───────────────────────────────────────────

class _AddVisitMemberSheet extends StatefulWidget {
  final int parentBookingId;
  final Set<String> parentTestIds;
  // Patient IDs already linked to this visit — excluded from the picker
  // so the technician cannot add the same person twice.
  final Set<int> linkedPatientIds;

  // The customer this visit belongs to. New members are always added under
  // this customer and share their mobile number (no mobile is typed in).
  final String customerName;
  final String customerMobile;

  const _AddVisitMemberSheet({
    required this.parentBookingId,
    required this.customerName,
    required this.customerMobile,
    required this.parentTestIds,
    required this.linkedPatientIds,
  });

  @override
  State<_AddVisitMemberSheet> createState() => _AddVisitMemberSheetState();
}

class _AddVisitMemberSheetState extends State<_AddVisitMemberSheet> {
  // 0 = patient info, 1 = test selection, 2 = queue review
  int _step = 0;
  // 'select' shows family cards; 'newPatient' shows the mobile+form
  String _mode = 'select';

  // ── Queued members awaiting Submit All ──────────────────────────────────
  final List<Map<String, dynamic>> _queuedMembers = [];

  // ── Family members (loaded on init) ─────────────────────────────────────
  bool _loadingFamily = true;
  bool _familyFailed = false;
  List<Map<String, dynamic>> _familyMembers = [];
  Map<String, dynamic>? _selectedFamilyMember;

  // ── New patient form ─────────────────────────────────────────────────────
  final _nameCtrl           = TextEditingController();
  final _dobCtrl            = TextEditingController();
  final _ageCtrl            = TextEditingController();
  final _healthCtrl         = TextEditingController();
  final List<TextEditingController> _doctorNameCtrls = [];
  // Set when Submit is tapped with a doctor name missing: every empty doctor
  // field then shows its error. (A SnackBar would open behind this sheet.)
  bool _showDoctorNameErrors = false;
  // Per queued member (same order as _queuedMembers): referred by 'self' or
  // 'doctor', and the prescription images picked for them (uploaded to the
  // member's new booking after Submit — same as the customer checkout).
  final List<String> _doctorTypes = [];
  final List<List<({Uint8List bytes, String name})>> _memberPres = [];
  final ImagePicker _presPicker = ImagePicker();
  bool _presPicking = false;
  static const int _maxPresPerMember = 5;
  // Set when "Next" finds this person already under the customer. Shown under
  // the name field until the name or date of birth changes.
  String? _dupError;
  String? _dupErrorKey;
  String get _formKey => '${_nameCtrl.text.trim().toLowerCase()}|$_dob';
  DateTime? _dob;
  int? _age;
  String? _gender;
  String? _relation;

  // ── Test selection ───────────────────────────────────────────────────────
  final Map<String, Map<String, String>> _selectedTestData = {};
  int? _testCategoryId;
  bool _testOffersOnly = false;
  final PackagePager _testPager = PackagePager();
  final TextEditingController _testSearchCtrl = TextEditingController();
  List<({int id, String name})> _memberCategories = [];
  final stt.SpeechToText _testSpeech = stt.SpeechToText();
  bool _testSpeechAvailable = false;
  bool _testListening = false;
  bool _isSaving = false;

  static const _relations = [
    'Self','Spouse','Father','Mother','Son','Daughter','Brother','Sister','Friend','Other',
  ];

  static const _avatarColors = [
    Color(0xFF1565C0), Color(0xFF2E7D32), Color(0xFFE65100),
    Color(0xFF6A1B9A), Color(0xFFC62828), Color(0xFF00695C),
    Color(0xFF4527A0), Color(0xFF558B2F), Color(0xFF00838F),
  ];

  @override
  void initState() {
    super.initState();
    _nameCtrl.addListener(_onFormChanged);
    _testSpeech.initialize().then((ok) { if (mounted) setState(() => _testSpeechAvailable = ok); });
    _loadFamilyMembers();
    _testPager.refresh();
    _loadCategories();
  }

  // Filter chips of the test step. Without them the list still works.
  Future<void> _loadCategories() async {
    try {
      final categories = await ApiService.getPackageCategoriesOrThrow();
      if (mounted) setState(() => _memberCategories = categories);
    } catch (e) {
      debugPrint('[_loadCategories] ERROR: $e');
    }
  }

  void _onFormChanged() { if (mounted) setState(() {}); }

  void _toggleTestVoice() async {
    if (_testListening) {
      _testSpeech.stop();
      setState(() => _testListening = false);
      return;
    }
    setState(() => _testListening = true);
    _testSpeech.listen(
      onResult: (result) {
        final words = result.recognizedWords;
        _testSearchCtrl.text = words;
        _testSearchCtrl.selection = TextSelection.fromPosition(TextPosition(offset: words.length));
        _testPager.setSearch(words);
      },
      listenOptions: stt.SpeechListenOptions(
        listenFor: const Duration(seconds: 10),
        pauseFor: const Duration(seconds: 3),
        listenMode: stt.ListenMode.search,
      ),
    );
  }

  // Family members minus anyone already on this visit or already queued this session.
  List<Map<String, dynamic>> get _availableMembers {
    final queuedIds = _queuedMembers
        .map((m) => (m['patientId'] as num?)?.toInt() ?? 0)
        .where((id) => id > 0)
        .toSet();
    return _familyMembers.where((m) {
      final id = (m['patient_id'] as num?)?.toInt() ?? 0;
      return !widget.linkedPatientIds.contains(id) && !queuedIds.contains(id);
    }).toList();
  }

  Future<void> _loadFamilyMembers() async {
    try {
      final members = await ApiService.getBookingFamilyOrThrow(widget.parentBookingId);
      if (!mounted) return;
      setState(() {
        _familyMembers = members;
        _loadingFamily = false;
        // Switch to form if no selectable members remain after filtering
        if (_availableMembers.isEmpty) _mode = 'newPatient';
      });
    } catch (e) {
      debugPrint('[_loadFamilyMembers] ERROR: $e');
      if (mounted) setState(() { _loadingFamily = false; _familyFailed = true; });
    }
  }

  void _retryFamily() {
    setState(() { _loadingFamily = true; _familyFailed = false; });
    _loadFamilyMembers();
  }

  @override
  void dispose() {
    _testSearchCtrl.dispose();
    _testPager.dispose();
    _nameCtrl.dispose();
    _dobCtrl.dispose();
    _ageCtrl.dispose();
    _healthCtrl.dispose();
    for (final c in _doctorNameCtrls) { c.dispose(); }
    super.dispose();
  }

  Color _avatarColor(String name) {
    if (name.isEmpty) return _avatarColors[0];
    return _avatarColors[name.codeUnitAt(0) % _avatarColors.length];
  }

  double get _selectedTotal => _selectedTestData.values
      .fold(0.0, (s, t) => s + (double.tryParse(t['price'] ?? '0') ?? 0));

  double get _queuedTotal => _queuedMembers
      .fold(0.0, (s, m) => s + ((m['total'] as num?)?.toDouble() ?? 0.0));

  void _setTestCategory(int? categoryId) {
    setState(() { _testCategoryId = categoryId; _testOffersOnly = false; _selectedTestData.clear(); });
    _testPager.setOffers(false);
    _testPager.setCategory(categoryId);
  }

  void _setTestOffersFilter() {
    setState(() { _testOffersOnly = !_testOffersOnly; _testCategoryId = null; _selectedTestData.clear(); });
    _testPager.setOffers(_testOffersOnly);
    if (_testOffersOnly) _testPager.setCategory(null);
  }

  void _selectFamilyMember(Map<String, dynamic> m) {
    setState(() {
      _selectedFamilyMember = m;
      _nameCtrl.text   = (m['patient_name']   as String?) ?? '';
    });
  }

  Future<void> _pickDob() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _dob ?? DateTime(now.year - 30),
      firstDate: DateTime(now.year - 120),
      lastDate: now,
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
            colorScheme: const ColorScheme.light(primary: AppColors.brandGreen)),
        child: child!,
      ),
    );
    if (picked != null && mounted) {
      // Picking a date fills Age (same as the customer "DOB or Age" fields).
      final age = ageFromDob(picked, today: now);
      setState(() {
        _dob = picked;
        _age = age;
        _dobCtrl.text = formatDob(picked);
        _ageCtrl.text = age.toString();
      });
    }
  }

  // Typing an age fills the date of birth: today's day/month, that many years
  // back (age 0 = born this year) — same rule as the customer side. Clearing
  // the age (or an age over 120) clears the date too, so a stale date is
  // never sent.
  void _onAgeChanged(String val) {
    final age = int.tryParse(val.trim());
    setState(() {
      if (age == null || age > 120) {
        _dob = null;
        _age = null;
        _dobCtrl.clear();
        return;
      }
      final dob = dobFromAge(age);
      _dob = dob;
      _age = age;
      _dobCtrl.text = formatDob(dob);
    });
  }

  void _onNextStep() {
    if (_mode == 'select') {
      if (_selectedFamilyMember == null) return;
    } else {
      if (_nameCtrl.text.trim().isEmpty) return;
      if (_dob == null) {
        AppMessages.error(context, 'Please enter a date of birth or age');
        return;
      }
      // Same person already under this customer or already queued?
      final newName = _nameCtrl.text.trim().toLowerCase();
      String dobKey(Object? v) => (v ?? '').toString().split('T').first;
      final newDob = '${_dob!.year}-${_dob!.month.toString().padLeft(2, '0')}-${_dob!.day.toString().padLeft(2, '0')}';
      bool same(Map<String, dynamic> m, String nameKey, String dobField) {
        if ((m[nameKey] as String? ?? '').trim().toLowerCase() != newName) return false;
        final d = dobKey(m[dobField]);
        return d.isEmpty || d == newDob;
      }
      final dup = _familyMembers.any((m) => same(m, 'patient_name', 'patient_dob')) ||
          _queuedMembers.any((m) => same(m, 'name', 'dob'));
      if (dup) {
        setState(() {
          _dupError = _availableMembers.isNotEmpty
              ? 'This member already exists under this customer. Pick them from the list instead.'
              : 'This member already exists under this customer.';
          _dupErrorKey = _formKey;
        });
        return;
      }
    }
    setState(() => _step = 1);
  }

  // Builds the member payload from the current form and appends to _queuedMembers,
  // then resets the form so the technician can add another member.
  void _addToQueue() {
    if (_selectedTestData.isEmpty) return;
    if (_mode == 'newPatient' && _dob == null) {
      AppMessages.error(context, 'Please enter a date of birth or age');
      return;
    }

    final String name;
    final String mobile;
    int? patientId;
    int? age;
    String? gender;
    String? relation;
    String? dobStr;

    if (_mode == 'select') {
      name      = (_selectedFamilyMember?['patient_name']   as String? ?? '').trim().toUpperCase();
      mobile    = (_selectedFamilyMember?['patient_mobile'] as String? ?? '').trim();
      patientId = (_selectedFamilyMember?['patient_id']     as num?)?.toInt();
      age       = (_selectedFamilyMember?['patient_age']    as num?)?.toInt();
      gender    = _selectedFamilyMember?['patient_gender']  as String?;
      relation  = _selectedFamilyMember?['patient_relation'] as String?;
    } else {
      name      = _nameCtrl.text.trim().toUpperCase();
      mobile    = widget.customerMobile.trim(); // shared with the customer
      patientId = null;                         // always a new patient
      age       = _age;
      gender    = _gender;
      relation  = _relation;
      if (_dob != null) {
        dobStr = '${_dob!.year}-${_dob!.month.toString().padLeft(2,'0')}-${_dob!.day.toString().padLeft(2,'0')}';
      }
    }

    final tests = _selectedTestData.values
        .map((t) => <String, dynamic>{
              'productId': int.tryParse(t['id'] ?? '0') ?? 0,
              'price': double.tryParse(t['price'] ?? '0') ?? 0.0,
            })
        .where((t) => (t['productId'] as int) > 0)
        .toList();

    final totalAmount = _selectedTotal;
    final needsDoc = _selectedTestData.values.any((t) => t['docRequired'] == 'yes');

    setState(() {
      _queuedMembers.add({
        'needsDoc':   needsDoc, // UI-only field, stripped before API call
        'name':       name,
        'mobile':     mobile,
        if (patientId != null) 'patientId': patientId,
        if (dobStr != null)    'dob':       dobStr,
        if (age != null)       'age':       age,
        if (gender != null)    'gender':    gender,
        if (relation != null)  'relation':  relation,
        if (_healthCtrl.text.trim().isNotEmpty) 'healthNotes': _healthCtrl.text.trim(),
        'tests': tests,
        'total': totalAmount,  // UI-only field, stripped before API call
      });
      _doctorNameCtrls.add(TextEditingController());
      _doctorTypes.add('self');
      _memberPres.add([]);
      _showDoctorNameErrors = false; // a new member starts without an error
      _step = 2;
    });
  }

  void _addAnotherMember() {
    setState(() {
      _step = 0;
      _mode = _availableMembers.isEmpty ? 'newPatient' : 'select';
      _selectedFamilyMember = null;
      _nameCtrl.clear();
      _dobCtrl.clear();
      _ageCtrl.clear();
      _healthCtrl.clear();
      _dob = null; _age = null; _gender = null; _relation = null;
      _selectedTestData.clear();
      _testPager.setSearch('');
      _testSearchCtrl.clear();
    });
  }

  Future<void> _submitAll() async {
    if (_queuedMembers.isEmpty) return;

    // Validate doctor name — required only when "Doctor" is chosen. Shown on
    // the fields themselves: a SnackBar would appear behind this sheet, unseen.
    var missingDoctor = false;
    for (var i = 0; i < _queuedMembers.length; i++) {
      if (_doctorTypes[i] == 'doctor' && _doctorNameCtrls[i].text.trim().isEmpty) {
        missingDoctor = true;
      }
    }
    if (missingDoctor) {
      setState(() => _showDoctorNameErrors = true);
      return;
    }

    setState(() => _isSaving = true);

    // Strip UI-only fields; doctor name is "Self" or the typed doctor name
    // (the same values the server received before).
    final apiMembers = _queuedMembers.asMap().entries.map((e) {
      final copy = Map<String, dynamic>.from(e.value);
      copy.remove('total');
      copy.remove('needsDoc');
      copy['doctorName'] = _doctorTypes[e.key] == 'doctor'
          ? _doctorNameCtrls[e.key].text.trim()
          : 'Self';
      return copy;
    }).toList();

    try {
      final result = await ApiService.addVisitMembers(
        parentBookingId: widget.parentBookingId,
        members: apiMembers,
      );
      if (!mounted) return;
      if (result != null) {
        // Members are added. Now attach each member's prescription to that
        // member's new booking (same calls the customer checkout uses). A
        // failed upload never undoes the add — it's reported afterwards.
        final created = (result['members'] as List? ?? []).cast<Map<String, dynamic>>();
        var presUploaded = 0;
        var presFailed = 0;
        for (var i = 0; i < _queuedMembers.length; i++) {
          final files = _memberPres[i];
          if (files.isEmpty) continue;
          final bookingId = i < created.length ? (created[i]['newBookingId'] as num?)?.toInt() : null;
          final patientId = i < created.length ? (created[i]['patientId'] as num?)?.toInt() : null;
          if (bookingId == null || patientId == null) {
            presFailed += files.length;
            continue;
          }
          try {
            final urls = <String>[];
            for (final f in files) {
              final url = await ApiService.uploadFile(f.bytes.toList(), f.name);
              if (url != null) {
                urls.add(url);
              } else {
                presFailed++;
              }
            }
            if (urls.isNotEmpty) {
              final ok = await ApiService.savePrescription(
                bookingId: bookingId, patientId: patientId, imageUrls: urls);
              if (ok) {
                presUploaded += urls.length;
              } else {
                presFailed += urls.length;
              }
            }
          } catch (e) {
            debugPrint('[_AddVisitMemberSheet._submitAll] prescription upload ERROR: $e');
            presFailed += files.length;
          }
        }
        if (!mounted) return;
        final firstName = (_queuedMembers.first['name'] as String? ?? '');
        Navigator.pop(context, {
          'count':        _queuedMembers.length,
          'firstName':    firstName,
          'members':      result['members'],
          'presUploaded': presUploaded,
          'presFailed':   presFailed,
        });
      } else {
        setState(() => _isSaving = false);
        AppMessages.error(context, 'Failed to add members — please retry');
      }
    } catch (e) {
      debugPrint('[_AddVisitMemberSheet._submitAll] ERROR: $e');
      if (mounted) {
        setState(() => _isSaving = false);
        AppMessages.error(context, 'Failed to add members — please retry');
      }
    }
  }

  // ── Build ────────────────────────────────────────────────────────────────

  bool get _canProceed {
    if (_step == 2) return _queuedMembers.isNotEmpty;
    if (_step == 1) return _selectedTestData.isNotEmpty;
    if (_mode == 'select') return _selectedFamilyMember != null;
    return _nameCtrl.text.trim().isNotEmpty && _dob != null;
  }

  String get _headerTitle {
    if (_step == 2) return 'Review Members (${_queuedMembers.length})';
    if (_step == 1) {
      final n = _mode == 'select'
          ? (_selectedFamilyMember?['patient_name'] as String? ?? _nameCtrl.text.trim())
          : _nameCtrl.text.trim();
      return 'Select Tests for $n';
    }
    if (_mode == 'newPatient' && _availableMembers.isNotEmpty) return 'Add New Member';
    return 'Add Family Member';
  }

  bool get _showBackArrow =>
      _step == 1 ||
      _step == 2 ||
      (_step == 0 && _mode == 'newPatient' && (_availableMembers.isNotEmpty || _familyFailed));

  void _onBack() {
    if (_step == 2) {
      // Return to test selection for the last queued member, or to patient form if queue is empty
      if (_queuedMembers.isNotEmpty) {
        _queuedMembers.removeLast();
        setState(() {
          _step = 1;
          _selectedTestData.clear();
        });
      } else {
        setState(() => _step = 0);
      }
    } else if (_step == 1) {
      setState(() { _step = 0; _selectedTestData.clear(); });
      _testPager.setSearch('');
      _testSearchCtrl.clear();
    } else if (_step == 0) {
      setState(() { _mode = 'select'; _nameCtrl.clear(); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final bottom = mq.padding.bottom;
    const stepLabels = ['Member', 'Tests', 'Review'];
    final stepIndex = _step.clamp(0, 2);
    return TechThemeScope(
      // Keeps the sheet (and its button) above the on-screen keyboard.
      child: Padding(
        padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
        child: DraggableScrollableSheet(
          initialChildSize: 0.85,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          expand: false,
          builder: (_, scroll) => Align(
            alignment: Alignment.bottomCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: TechRadius.sheetTop,
                ),
                child: Column(children: [
                  const TechSheetHandleBar(),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(TechSpace.sm, 0, TechSpace.gutter, 0),
                    child: Row(children: [
                      if (_showBackArrow)
                        IconButton(
                          onPressed: _onBack,
                          tooltip: 'Back',
                          icon: const Icon(Icons.arrow_back_rounded, size: 22,
                              color: TechColors.textPrimary),
                        )
                      else
                        const SizedBox(width: TechSpace.md),
                      Expanded(
                        child: Text(
                          _headerTitle,
                          style: TechText.sheetTitle,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: TechSpace.sm),
                      Semantics(
                        label: 'Step ${stepIndex + 1} of 3, ${stepLabels[stepIndex]}',
                        excludeSemantics: true,
                        child: Text('${stepIndex + 1}/3',
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                                color: TechColors.brand)),
                      ),
                    ]),
                  ),
                  const SizedBox(height: TechSpace.xs),
                  // Step progress
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: TechSpace.gutter),
                    child: Row(children: [
                      for (var i = 0; i < 3; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        Expanded(
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            height: 4,
                            decoration: BoxDecoration(
                              color: i <= stepIndex ? TechColors.brand : TechColors.border,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ],
                    ]),
                  ),
                  const SizedBox(height: TechSpace.sm),
                  const Divider(height: 1),
                  Expanded(child: switch (_step) {
                    0 => _buildStep0(scroll),
                    1 => _buildTestStep(scroll),
                    _ => _buildReviewStep(scroll),
                  }),
                  const Divider(height: 1),
                  Padding(
                    padding: EdgeInsets.fromLTRB(TechSpace.gutter, TechSpace.md, TechSpace.gutter,
                        (mq.viewInsets.bottom > 0 ? 0 : bottom) + TechSpace.md),
                    child: TechButton(
                      loading: _isSaving,
                      onPressed: _isSaving ? null : switch (_step) {
                        0 => _canProceed ? _onNextStep : null,
                        1 => _canProceed ? _addToQueue : null,
                        _ => _canProceed ? _submitAll  : null,
                      },
                      label: switch (_step) {
                        0 => 'Next: Select Tests',
                        1 => _selectedTestData.isEmpty
                            ? 'Select at least one test'
                            : 'Add to Queue · ₹${_inr(_selectedTotal)}',
                        _ => 'Submit ${_queuedMembers.length} Member${_queuedMembers.length == 1 ? '' : 's'}'
                            ' · ₹${_inr(_queuedTotal)}',
                      },
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStep0(ScrollController scroll) =>
      _mode == 'select' ? _buildSelectMode(scroll) : _buildNewPatientForm(scroll);

  // ── Step 0-A: Family member cards ────────────────────────────────────────

  Widget _buildSelectMode(ScrollController scroll) {
    if (_loadingFamily) {
      return const TechFamilyListSkeleton();
    }
    return SingleChildScrollView(
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(TechSpace.gutter, TechSpace.md, TechSpace.gutter, TechSpace.sm),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('Select a family member', style: TechText.bodySecondary),
        const SizedBox(height: TechSpace.sm),

        if (_familyFailed)
          TechRetryBanner(
            message: "We couldn't load the family members. The person may already be on the list.",
            onRetry: _retryFamily,
          )
        // One bordered list, compact rows.
        else Container(
          decoration: BoxDecoration(
            borderRadius: TechRadius.mdAll,
            border: Border.all(color: TechColors.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(children: [
            for (var i = 0; i < _availableMembers.length; i++) ...[
              if (i > 0) const Divider(height: 1, color: TechColors.border),
              _buildFamilyCard(_availableMembers[i]),
            ],
          ]),
        ),

        // Add new customer — search by mobile or create a new patient.
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => setState(() => _mode = 'newPatient'),
            icon: const Icon(Icons.person_add_alt_1_outlined, size: 18),
            label: const Text('Add new customer'),
            style: TextButton.styleFrom(
              foregroundColor: TechColors.brand,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(48, TechSize.minTouch),
              textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _buildFamilyCard(Map<String, dynamic> m) {
    final name     = (m['patient_name']   as String?) ?? '';
    final relation = (m['patient_relation'] as String?) ?? '';
    final mobile   = (m['patient_mobile'] as String?) ?? '';
    final isSelected = _selectedFamilyMember == m;
    final initial  = name.isNotEmpty ? name[0].toUpperCase() : '?';
    final color    = _avatarColor(name);

    // A row inside the bordered list built by _buildSelectMode.
    return Material(
        color: isSelected ? TechColors.brandSurface : Colors.white,
        child: InkWell(
          onTap: () => _selectFamilyMember(m),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(children: [
              CircleAvatar(
                radius: 17,
                backgroundColor: color.withValues(alpha: 0.15),
                child: Text(initial,
                    style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 14)),
              ),
              const SizedBox(width: 10),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name, style: TechText.cardTitle),
                const SizedBox(height: 2),
                Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  if (relation.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(relation, style: TextStyle(
                          fontSize: 11, color: color, fontWeight: FontWeight.w600)),
                    ),
                  if (mobile.isNotEmpty)
                    Text(mobile, style: TechText.caption),
                ]),
              ])),
              Icon(
                isSelected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                size: 22,
                color: isSelected ? TechColors.brand : TechColors.textHint,
              ),
            ]),
          ),
        ),
    );
  }

  // ── Step 0-B: New patient form ────────────────────────────────────────────

  // Compact field look for this form: label floats inside the box, ~44px tall.
  InputDecoration _compactField(String label, IconData icon,
      {bool required = false, String? hint, Widget? suffix}) {
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c, width: w),
        );
    return InputDecoration(
      label: Text.rich(TextSpan(text: label, children: [
        if (required) const TextSpan(text: ' *', style: TextStyle(color: Colors.red)),
      ])),
      labelStyle: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
      hintText: hint,
      hintStyle: const TextStyle(color: AppColors.textHint, fontSize: 13),
      prefixIcon: Icon(icon, size: 18, color: AppColors.textHint),
      prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 40),
      suffixIcon: suffix,
      counterText: '',
      isDense: true,
      filled: true,
      fillColor: AppColors.background,
      contentPadding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
      border: border(AppColors.divider),
      enabledBorder: border(AppColors.divider),
      focusedBorder: border(AppColors.brandGreen, 1.5),
    );
  }

  Widget _buildNewPatientForm(ScrollController scroll) {
    const gap = SizedBox(height: 10);
    return SingleChildScrollView(
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // Full name
        TextField(
          controller: _nameCtrl,
          keyboardType: TextInputType.name,
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z ]'))],
          textCapitalization: TextCapitalization.words,
          style: const TextStyle(fontSize: 13.5),
          decoration: _compactField('Full name', Icons.person_outline, required: true).copyWith(
            errorText: (_dupError != null && _dupErrorKey == _formKey) ? _dupError : null,
            errorMaxLines: 2,
          ),
        ),
        gap,

        // DOB or Age — same pair as the customer "Add Family Member" form:
        // pick a date (fills Age) or type an age (fills the date).
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            flex: 3,
            child: Semantics(
              button: true,
              label: 'Date of birth',
              value: _dobCtrl.text,
              child: GestureDetector(
                onTap: _pickDob,
                child: AbsorbPointer(
                  child: TextField(
                    controller: _dobCtrl,
                    readOnly: true,
                    style: const TextStyle(fontSize: 13.5),
                    decoration: _compactField('DOB', Icons.cake_outlined,
                        required: true,
                        hint: 'DD/MM/YYYY',
                        suffix: const Icon(Icons.calendar_month_outlined, size: 18, color: TechColors.brand)),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: TextField(
              controller: _ageCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(3),
              ],
              onChanged: _onAgeChanged,
              style: const TextStyle(fontSize: 13.5),
              decoration: _compactField('Age', Icons.numbers_outlined, hint: 'e.g. 25'),
            ),
          ),
        ]),
        // Typed age over 120: say why the date didn't fill.
        if ((int.tryParse(_ageCtrl.text.trim()) ?? 0) > 120) ...[
          const SizedBox(height: 4),
          const Text('Enter an age between 0 and 120',
              style: TextStyle(fontSize: 12, color: TechColors.error)),
        ],
        gap,

        // Gender — label and chips on one line.
        Row(children: [
          const SizedBox(
            width: 58,
            child: Text('Gender', style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
          Expanded(
            child: Wrap(
              spacing: 6, runSpacing: 6,
              children: ['Male', 'Female', 'Other'].map((g) => Semantics(
                button: true,
                selected: _gender == g,
                child: GestureDetector(
                  onTap: () => setState(() => _gender = g),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: _gender == g ? AppColors.brandGreen : Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                          color: _gender == g ? AppColors.brandGreen : AppColors.divider),
                    ),
                    child: Text(g, style: TextStyle(
                        fontSize: 12.5, fontWeight: FontWeight.w600,
                        color: _gender == g ? Colors.white : AppColors.textSecondary)),
                  ),
                ),
              )).toList(),
            ),
          ),
        ]),
        gap,

        // Relation
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: AppColors.background,
            border: Border.all(color: AppColors.divider),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(children: [
            const Icon(Icons.group_outlined, size: 18, color: AppColors.textHint),
            const SizedBox(width: 8),
            Expanded(
              child: DropdownButton<String>(
                value: _relation,
                isExpanded: true,
                underline: const SizedBox(),
                hint: const Text('Relation to primary patient',
                    style: TextStyle(fontSize: 13, color: AppColors.textHint)),
                style: const TextStyle(fontSize: 13, color: AppColors.textPrimary),
                items: _relations.map((r) =>
                    DropdownMenuItem(value: r, child: Text(r))).toList(),
                onChanged: (v) => setState(() => _relation = v),
              ),
            ),
          ]),
        ),
        gap,

        // Health condition — one line, grows while typing.
        TextField(
          controller: _healthCtrl,
          minLines: 1,
          maxLines: 3,
          style: const TextStyle(fontSize: 13.5),
          decoration: _compactField('Health condition / notes', Icons.medical_information_outlined,
              hint: 'e.g. Diabetes, Hypertension, Thyroid…'),
        ),
        const SizedBox(height: 16),
      ]),
    );
  }

  // ── Step 1: Test selection ────────────────────────────────────────────────

  Widget _buildTestStep(ScrollController scroll) {
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: TechColors.border),
            ),
            child: Row(children: [
              const SizedBox(width: 10),
              const Icon(Icons.search_rounded, size: 18, color: TechColors.textHint),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _testSearchCtrl,
                  onChanged: (v) => _testPager.setSearch(v),
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    filled: false,
                    hintText: 'Search tests & packages…',
                    hintStyle: TextStyle(color: TechColors.textHint, fontSize: 13),
                    contentPadding: EdgeInsets.symmetric(vertical: 10),
                  ),
                ),
              ),
              if (_testSpeechAvailable)
                GestureDetector(
                  onTap: _toggleTestVoice,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(
                      _testListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                      size: 20,
                      color: _testListening ? TechColors.brand : TechColors.textHint,
                    ),
                  ),
                ),
            ]),
          ),
          if (_memberCategories.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 36,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  _TechCategoryChip(
                    label: 'Offers',
                    selected: _testOffersOnly,
                    onTap: _setTestOffersFilter,
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: _TechCategoryChip(
                      label: 'All',
                      selected: _testCategoryId == null && !_testOffersOnly,
                      onTap: () => _setTestCategory(null),
                    ),
                  ),
                  ..._memberCategories.map((cat) => Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: _TechCategoryChip(
                      label: cat.name,
                      selected: _testCategoryId == cat.id,
                      onTap: () => _setTestCategory(
                          _testCategoryId == cat.id ? null : cat.id),
                    ),
                  )),
                ],
              ),
            ),
          ],
        ]),
      ),
      Expanded(
        child: ListenableBuilder(
          listenable: _testPager,
          builder: (context, _) {
            if (_testPager.loading) {
              return const TechPickerSkeleton(padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4));
            }
            if (_testPager.failed) {
              return SingleChildScrollView(controller: scroll, child: _pickerError(_testPager));
            }
            final results = _testPager.items
                .where((t) => !widget.parentTestIds.contains(t.id))
                .toList();
            if (results.isEmpty) {
              return const TechEmptyState(icon: Icons.search_off_rounded, title: 'No tests found');
            }
            return NotificationListener<ScrollNotification>(
              onNotification: _testPager.onScroll,
              child: ListView.separated(
                controller: scroll,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                itemCount: results.length + (_testPager.loadingMore ? 1 : 0),
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  if (i == results.length) {
                    return const Padding(
                      padding: EdgeInsets.all(8),
                      child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    );
                  }
                  final item = results[i];
                  final id = item.id;
                  final labOnly = !item.availableForHome;
                  final tMap = {
                    'id': id, 'name': item.name,
                    'category': item.category,
                    'price': item.finalPrice.toStringAsFixed(0),
                    'docRequired': item.docRequired ? 'yes' : 'no',
                    'package_type': item.packageType ?? '',
                    'test_code': item.testCode ?? '',
                    'report_status': item.reportStatus,
                    'param_count': item.paramCount?.toString() ?? '',
                    'available_for_home': item.availableForHome ? 'yes' : 'no',
                    'available_for_lab': item.availableForLab ? 'yes' : 'no',
                  };
                  return _PickTestRow(
                    name: item.name,
                    price: item.finalPrice.toStringAsFixed(0),
                    isPackage: item.type == 'package',
                    needsDoc: item.docRequired,
                    selected: _selectedTestData.containsKey(id),
                    testCode: item.testCode,
                    reportStatus: item.reportStatus,
                    paramCount: item.paramCount,
                    disabled: labOnly,
                    disabledReason: labOnly ? 'Lab visit only' : null,
                    onTap: () => setState(() {
                      if (_selectedTestData.containsKey(id)) {
                        _selectedTestData.remove(id);
                      } else {
                        _selectedTestData[id] = tMap;
                      }
                    }),
                    infoTest: item,
                  );
                },
              ),
            );
          },
        ),
      ),
    ]);
  }

  // ── Referred by (Self / Doctor) + optional prescription, per member ────────
  // Same choices as the customer checkout's "Additional Details".

  void _setReferral(int i, String type) {
    setState(() {
      _doctorTypes[i] = type;
      if (type == 'self') {
        // Self: no doctor name and no prescription (both hidden).
        _doctorNameCtrls[i].clear();
        _memberPres[i].clear();
      }
    });
  }

  void _showMemberPresSource(int i) {
    showTechSheet<void>(
      context: context,
      title: 'Upload prescription',
      subtitle: 'Add a photo of the prescription',
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, children: [
        TechOptionCard(
          icon: Icons.camera_alt_outlined,
          title: 'Camera',
          subtitle: 'Take a photo now',
          onTap: () {
            Navigator.pop(sheetCtx);
            _pickMemberPres(i, ImageSource.camera);
          },
        ),
        const SizedBox(height: TechSpace.md),
        TechOptionCard(
          icon: Icons.photo_library_outlined,
          title: 'Gallery',
          subtitle: 'Choose from your photos',
          onTap: () {
            Navigator.pop(sheetCtx);
            _pickMemberPres(i, ImageSource.gallery);
          },
        ),
      ]),
    );
  }

  Future<void> _pickMemberPres(int i, ImageSource source) async {
    if (_presPicking || i >= _memberPres.length) return;
    final files = _memberPres[i];
    if (files.length >= _maxPresPerMember) return;
    setState(() => _presPicking = true);
    try {
      // Same size limits as the booking screen's prescription upload.
      if (source == ImageSource.gallery) {
        final images = await _presPicker.pickMultiImage(imageQuality: 80, maxWidth: 1600, maxHeight: 1600);
        for (final f in images.take(_maxPresPerMember - files.length)) {
          files.add((bytes: await f.readAsBytes(), name: f.name));
        }
      } else {
        final f = await _presPicker.pickImage(
            source: ImageSource.camera, imageQuality: 80, maxWidth: 1600, maxHeight: 1600);
        if (f != null) files.add((bytes: await f.readAsBytes(), name: f.name));
      }
    } catch (e) {
      debugPrint('[_AddVisitMemberSheet._pickMemberPres] ERROR: $e');
    }
    if (mounted) setState(() => _presPicking = false);
  }

  Widget _buildReferral(int i, String name, bool needsDoc) {
    final isDoctor = _doctorTypes[i] == 'doctor';
    final files = _memberPres[i];
    final nameMissing = _showDoctorNameErrors && isDoctor && _doctorNameCtrls[i].text.trim().isEmpty;

    // Shown inside the member's review card (no box of its own).
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('Referred by',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
          const SizedBox(width: 10),
          Expanded(
            child: _ReferralChip(
              label: 'Self',
              icon: Icons.person_outline_rounded,
              selected: !isDoctor,
              onTap: () => _setReferral(i, 'self'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _ReferralChip(
              label: 'Doctor',
              icon: Icons.local_hospital_outlined,
              selected: isDoctor,
              onTap: () => _setReferral(i, 'doctor'),
            ),
          ),
        ]),

        if (isDoctor) ...[
          const SizedBox(height: 10),
          TextField(
            controller: _doctorNameCtrls[i],
            maxLength: 150,
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z .]'))],
            textCapitalization: TextCapitalization.words,
            style: const TextStyle(fontSize: 14),
            // Rebuild so the error clears as soon as a name is typed.
            onChanged: (_) { if (_showDoctorNameErrors) setState(() {}); },
            decoration: InputDecoration(
              labelText: 'Doctor name *',
              hintText: 'Doctor name for $name',
              errorText: nameMissing ? 'Enter the doctor\'s name' : null,
              prefixIcon: const Icon(Icons.local_hospital_outlined, size: 18, color: AppColors.textHint),
              counterText: '',
              filled: true,
              fillColor: AppColors.background,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: AppColors.divider),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: AppColors.brandGreen, width: 1.5),
              ),
              errorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: TechColors.error),
              ),
              focusedErrorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: TechColors.error, width: 1.5),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(children: [
            const Text('Prescription',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textSecondary)),
            const SizedBox(width: 6),
            Text(needsDoc ? '· Required for this test' : '· Optional',
                style: TextStyle(
                    fontSize: 12,
                    color: needsDoc ? TechColors.warning : AppColors.textHint,
                    fontWeight: needsDoc ? FontWeight.w600 : FontWeight.w400)),
          ]),
          if (needsDoc && files.isEmpty) ...[
            const SizedBox(height: 4),
            const Text('Add it now, or later from the Prescription section.',
                style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
          ],
          const SizedBox(height: 8),
          SizedBox(
            height: 60, // 56px tiles + room for the ✕ badge
            child: ListView.separated(
              padding: const EdgeInsets.only(top: 4, right: 6),
              clipBehavior: Clip.none,
              scrollDirection: Axis.horizontal,
              itemCount: files.length + (files.length < _maxPresPerMember ? 1 : 0),
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, k) {
                if (k == files.length) {
                  // Add tile
                  return Semantics(
                    button: true,
                    label: 'Add prescription for $name',
                    excludeSemantics: true,
                    child: GestureDetector(
                      onTap: _presPicking ? null : () => _showMemberPresSource(i),
                      child: Container(
                        width: 56,
                        decoration: BoxDecoration(
                          color: TechColors.brandSurface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: AppColors.brandGreenLight, width: 1.4),
                        ),
                        child: _presPicking
                            ? const Center(
                                child: SizedBox(width: 20, height: 20,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)))
                            : const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                                Icon(Icons.add_photo_alternate_outlined, size: 20, color: AppColors.brandGreen),
                                SizedBox(height: 2),
                                Text('Add', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600,
                                    color: AppColors.brandGreen)),
                              ]),
                      ),
                    ),
                  );
                }
                final f = files[k];
                return Stack(clipBehavior: Clip.none, children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(f.bytes, width: 56, height: 56, fit: BoxFit.cover),
                  ),
                  Positioned(
                    top: -6,
                    right: -6,
                    child: Semantics(
                      button: true,
                      label: 'Remove prescription image',
                      excludeSemantics: true,
                      child: GestureDetector(
                        onTap: () => setState(() => files.removeAt(k)),
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: const BoxDecoration(color: TechColors.error, shape: BoxShape.circle),
                          child: const Icon(Icons.close_rounded, size: 14, color: Colors.white),
                        ),
                      ),
                    ),
                  ),
                ]);
              },
            ),
          ),
          if (files.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('${files.length} of $_maxPresPerMember added · uploads after Submit',
                style: const TextStyle(fontSize: 11, color: AppColors.textHint)),
          ],
        ],
      ]);
  }

  // ── Step 2: Queue review ──────────────────────────────────────────────────

  Widget _buildReviewStep(ScrollController scroll) {
    return SingleChildScrollView(
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [

        // Info banner
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          margin: const EdgeInsets.only(bottom: 12),
          decoration: BoxDecoration(
            color: AppColors.brandGreenSurface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.brandGreenLight),
          ),
          child: const Row(children: [
            Icon(Icons.info_outline_rounded, size: 16, color: AppColors.brandGreen),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Payment is collected after submit, in Collect Payment.',
                style: TextStyle(fontSize: 12, color: AppColors.brandGreen),
              ),
            ),
          ]),
        ),

        // Member cards
        ..._queuedMembers.asMap().entries.map((entry) {
          final i = entry.key;
          final m = entry.value;
          final name   = m['name'] as String? ?? '';
          final mobile = m['mobile'] as String? ?? '';
          final total  = (m['total'] as num?)?.toDouble() ?? 0.0;
          final tests  = m['tests'] as List? ?? [];
          final color  = _avatarColor(name);
          final initial = name.isNotEmpty ? name[0].toUpperCase() : '?';

          // One card per member: who, total, test count, then Referred by.
          return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.divider),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  CircleAvatar(
                    radius: 17,
                    backgroundColor: color.withValues(alpha: 0.15),
                    child: Text(initial,
                        style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 13)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(child: Text(
                          [name, mobile].where((s) => s.isNotEmpty).join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary))),
                      const SizedBox(width: 8),
                      Text('₹${_inr(total)}',
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                              color: AppColors.textPrimary)),
                    ]),
                    const SizedBox(height: 2),
                    Text('${tests.length} test${tests.length == 1 ? '' : 's'}',
                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                  ])),
                  IconButton(
                    onPressed: () => setState(() {
                      _queuedMembers.removeAt(i);
                      _doctorNameCtrls[i].dispose();
                      _doctorNameCtrls.removeAt(i);
                      _doctorTypes.removeAt(i);
                      _memberPres.removeAt(i);
                    }),
                    tooltip: 'Remove member',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                    icon: const Icon(Icons.close_rounded, size: 18, color: AppColors.textHint),
                  ),
                ]),
                const Divider(height: 18),
                _buildReferral(i, name, m['needsDoc'] == true),
                ]),
          );
        }),

        // "Add Another Member" — visible while under the 4-member cap
        if (_queuedMembers.length < 4) ...[
          const SizedBox(height: 4),
          GestureDetector(
            onTap: _addAnotherMember,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.brandGreenLight),
              ),
              child: const Row(children: [
                SizedBox(
                  width: 36, height: 36,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: AppColors.brandGreenSurface,
                      borderRadius: BorderRadius.all(Radius.circular(18)),
                    ),
                    child: Icon(Icons.person_add_rounded, size: 18, color: AppColors.brandGreen),
                  ),
                ),
                SizedBox(width: 12),
                Expanded(child: Text('Add Another Member',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500,
                        color: AppColors.brandGreen))),
                Icon(Icons.chevron_right_rounded, color: AppColors.brandGreen, size: 18),
              ]),
            ),
          ),
          const SizedBox(height: 8),
        ],

        // Total
        if (_queuedMembers.isNotEmpty) ...[
          const Divider(height: 24),
          Row(children: [
            const Text('Total to collect',
                style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
            const Spacer(),
            Text('₹${_inr(_queuedTotal)}',
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary)),
          ]),
          const SizedBox(height: 8),
        ],
      ]),
    );
  }
}

// ── QR Payment Sheet ──────────────────────────────────────────────────────────
// Shows a Razorpay UPI QR code with a 5-minute countdown. Polls the server
// every 4 s. Pops with the Razorpay payment ID on success, null on cancel.
enum _QrState { loading, ready, paid, expired, error }

class _QrPaymentSheet extends StatefulWidget {
  final int bookingId;
  final double amount;
  final List<int>? bookingIds;
  final String? partialReason;
  const _QrPaymentSheet({required this.bookingId, required this.amount, this.bookingIds, this.partialReason});

  @override
  State<_QrPaymentSheet> createState() => _QrPaymentSheetState();
}

class _QrPaymentSheetState extends State<_QrPaymentSheet> {
  static const int _totalSeconds = 300; // 5 minutes

  _QrState _state = _QrState.loading;
  String? _qrId;
  String? _imageUrl;
  String? _errorMsg;
  int _remaining = _totalSeconds;

  Timer? _pollTimer;
  Timer? _countdownTimer;

  @override
  void initState() {
    super.initState();
    _generateQr();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _countdownTimer?.cancel();
    super.dispose();
  }

  Future<void> _generateQr() async {
    _pollTimer?.cancel();
    _countdownTimer?.cancel();
    setState(() { _state = _QrState.loading; _remaining = _totalSeconds; _errorMsg = null; });

    final data = await ApiService.createQrCode(bookingId: widget.bookingId, amount: widget.amount, bookingIds: widget.bookingIds, partialReason: widget.partialReason);
    if (!mounted) return;
    if (data == null) {
      setState(() { _state = _QrState.error; _errorMsg = 'Could not generate QR. Check your connection and try again.'; });
      return;
    }

    setState(() {
      _state    = _QrState.ready;
      _qrId     = data['qrId'] as String?;
      _imageUrl = data['imageUrl'] as String?;
    });

    // Countdown — tick every second
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remaining <= 1) {
        _countdownTimer?.cancel();
        _pollTimer?.cancel();
        if (mounted) setState(() => _state = _QrState.expired);
      } else {
        setState(() => _remaining--);
      }
    });

    // Poll server every 4 s
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) async {
      if (_qrId == null || !mounted) return;
      final status = await ApiService.getQrStatus(_qrId!);
      if (!mounted) return;
      if (status != null && status['paid'] == true) {
        _pollTimer?.cancel();
        _countdownTimer?.cancel();
        setState(() => _state = _QrState.paid);
        await Future.delayed(const Duration(milliseconds: 1600));
        if (mounted) Navigator.of(context).pop(status['paymentId'] as String?);
      }
    });
  }

  String get _timerLabel {
    final m = _remaining ~/ 60;
    final s = (_remaining % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return TechThemeScope(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
          child: Container(
            height: mq.size.height * 0.82,
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: TechRadius.sheetTop,
            ),
            child: Column(
              children: [
                const TechSheetHandleBar(),
                const Text('UPI Payment', style: TechText.sheetTitle),
                const SizedBox(height: TechSpace.sm),

                Expanded(child: _buildBody()),

                // Cancel / close button at bottom
                if (_state != _QrState.paid)
                  Padding(
                    padding: EdgeInsets.fromLTRB(TechSpace.xxl, 0, TechSpace.xxl,
                        mq.padding.bottom + TechSpace.xl),
                    child: TechButton.secondary(
                      label: 'Cancel',
                      onPressed: () => Navigator.of(context).pop(null),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    switch (_state) {
      case _QrState.loading:
        return const TechLoadingState(label: 'Generating QR code…');

      case _QrState.error:
        return TechErrorState(
          title: "Couldn't generate the QR",
          message: _errorMsg ?? 'Something went wrong',
          retryLabel: 'Try Again',
          onRetry: _generateQr,
        );

      case _QrState.expired:
        return TechEmptyState(
          icon: Icons.timer_off_rounded,
          title: 'QR Code Expired',
          message: 'The 5-minute window passed.\nGenerate a new code to try again.',
          actionLabel: 'Generate New QR',
          onAction: _generateQr,
        );

      case _QrState.paid:
        return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 84, height: 84,
              decoration: const BoxDecoration(
                color: TechColors.brandSurface,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.check_rounded, color: TechColors.brand, size: 46),
            ),
            const SizedBox(height: TechSpace.xl),
            const Text('Payment Received!',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
            const SizedBox(height: 6),
            Text('₹${_inr(widget.amount)} collected via UPI', style: TechText.bodySecondary),
          ]),
        );

      case _QrState.ready:
        final urgent = _remaining <= 60;
        return Padding(
          padding: const EdgeInsets.fromLTRB(TechSpace.xxl, 0, TechSpace.xxl, 0),
          child: Column(
            children: [
              const Text('AMOUNT TO PAY', style: TechText.overline),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('₹${_inr(widget.amount)}',
                    style: const TextStyle(
                        fontSize: 30, fontWeight: FontWeight.w700,
                        color: TechColors.textPrimary, letterSpacing: -0.5)),
              ),
              const SizedBox(height: TechSpace.lg),

              // QR image inside a light frame
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(TechSpace.md),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: TechRadius.lgAll,
                    border: Border.all(color: TechColors.border),
                  ),
                  child: _imageUrl != null
                      ? Image.network(
                          _imageUrl!,
                          fit: BoxFit.contain,
                          loadingBuilder: (_, child, progress) => progress == null
                              ? child
                              : const TechLoadingState(),
                          errorBuilder: (_, __, ___) => const TechEmptyState(
                            icon: Icons.broken_image_outlined,
                            title: 'Could not load QR image',
                            message: 'Check your internet connection.',
                          ),
                        )
                      : const TechEmptyState(
                          icon: Icons.qr_code_2_rounded,
                          title: 'QR code not available',
                        ),
                ),
              ),

              const SizedBox(height: TechSpace.md),
              const Text('Ask the customer to scan with any UPI app',
                  textAlign: TextAlign.center, style: TechText.bodySecondary),
              const SizedBox(height: TechSpace.sm),

              // Time left
              TechStatusChip(
                icon: Icons.timer_outlined,
                label: 'Expires in $_timerLabel',
                tone: urgent ? TechTone.error : TechTone.neutral,
              ),

              const SizedBox(height: TechSpace.lg),
            ],
          ),
        );
    }
  }
}

// ── Technician reschedule sheet ───────────────────────────────────────────────
// Lists the technician's own free times for the next few days (GET
// /api/technicians/reschedule-slots). Pops a _RescheduleChoice, or null.

class _RescheduleChoice {
  final int availableSlotId;
  final String label; // "Wed, 18 Nov · 10:00 AM"
  const _RescheduleChoice(this.availableSlotId, this.label);
}

class _TechRescheduleSheet extends StatefulWidget {
  final String customerName;
  final String currentWhen;
  const _TechRescheduleSheet({required this.customerName, required this.currentWhen});

  @override
  State<_TechRescheduleSheet> createState() => _TechRescheduleSheetState();
}

class _TechRescheduleSheetState extends State<_TechRescheduleSheet> {
  bool _loading = true;
  String? _error;
  List<({String date, List<Map<String, dynamic>> slots})> _days = [];
  int _dayIndex = 0;
  int? _slotId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    final res = await ApiService.getTechnicianRescheduleSlots();
    if (!mounted) return;
    if (res['success'] == true) {
      final data = (res['data'] as List? ?? []).cast<Map<String, dynamic>>();
      setState(() {
        _days = data.map((d) => (
          date: d['date'] as String,
          slots: (d['slots'] as List? ?? []).cast<Map<String, dynamic>>(),
        )).where((d) => d.slots.isNotEmpty).toList();
        _dayIndex = 0;
        _slotId = null;
        _loading = false;
      });
    } else {
      setState(() {
        _loading = false;
        _error = AppMessages.serverMessage(res['message'], fallback: 'We couldn\'t load your free times.');
      });
    }
  }

  static const _wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _mo = ['', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

  DateTime _parse(String ymd) => DateTime.parse(ymd);

  String _dayTop(String ymd) {
    final d = _parse(ymd);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = DateTime(d.year, d.month, d.day).difference(today).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Tomorrow';
    return _wd[d.weekday - 1];
  }

  String _dayBottom(String ymd) {
    final d = _parse(ymd);
    return '${d.day} ${_mo[d.month]}';
  }

  String _longDay(String ymd) {
    final d = _parse(ymd);
    return '${_wd[d.weekday - 1]}, ${d.day} ${_mo[d.month]}';
  }

  @override
  Widget build(BuildContext context) {
    final day = _days.isEmpty ? null : _days[_dayIndex.clamp(0, _days.length - 1)];
    final selected = day?.slots.where((s) => (s['available_slot_id'] as num?)?.toInt() == _slotId).firstOrNull;

    Widget body;
    if (_loading) {
      body = const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: TechLoadingState(label: 'Loading your free times…'),
      );
    } else if (_error != null) {
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        TechBanner(message: _error!, tone: TechTone.error),
        const SizedBox(height: TechSpace.md),
        TechButton.secondary(onPressed: _load, icon: Icons.refresh_rounded, label: 'Try again'),
      ]);
    } else if (day == null) {
      body = const TechEmptyState(
        icon: Icons.event_busy_outlined,
        title: 'No free times',
        message: 'You have no free times in the next 7 days. Add availability in Schedule, then try again.',
      );
    } else {
      body = Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        // Day chips
        SizedBox(
          height: 56,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: _days.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final sel = i == _dayIndex;
              return Semantics(
                button: true,
                selected: sel,
                label: '${_longDay(_days[i].date)}, ${_days[i].slots.length} free',
                excludeSemantics: true,
                child: Material(
                  color: sel ? TechColors.brand : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: TechRadius.mdAll,
                    side: BorderSide(color: sel ? TechColors.brand : TechColors.border),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => setState(() { _dayIndex = i; _slotId = null; }),
                    child: SizedBox(
                      width: 68,
                      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Text(_dayTop(_days[i].date),
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600,
                                color: sel ? Colors.white : TechColors.textSecondary)),
                        const SizedBox(height: 2),
                        Text(_dayBottom(_days[i].date),
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800,
                                color: sel ? Colors.white : TechColors.textPrimary)),
                      ]),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: TechSpace.md),
        Text('Free times · ${_longDay(day.date)}', style: TechText.caption),
        const SizedBox(height: TechSpace.sm),
        // Time chips
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 220),
          child: SingleChildScrollView(
            child: Wrap(spacing: 8, runSpacing: 8, children: [
              for (final s in day.slots)
                Builder(builder: (_) {
                  final id = (s['available_slot_id'] as num).toInt();
                  final sel = id == _slotId;
                  return Semantics(
                    button: true,
                    selected: sel,
                    excludeSemantics: true,
                    label: s['label'] as String? ?? '',
                    child: Material(
                      color: sel ? TechColors.brandSurface : Colors.white,
                      shape: StadiumBorder(side: BorderSide(
                          color: sel ? TechColors.brand : TechColors.border, width: sel ? 1.5 : 1)),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => setState(() => _slotId = id),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 40, minWidth: 92),
                          child: Center(
                            widthFactor: 1,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                              child: Text(s['label'] as String? ?? '',
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
                                      color: sel ? TechColors.brand : TechColors.textPrimary)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }),
            ]),
          ),
        ),
      ]);
    }

    return TechThemeScope(
      child: TechSheetFrame(
        title: 'Reschedule booking',
        subtitle: 'Call ${widget.customerName} to agree the new time first. You keep this booking.',
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: const BoxDecoration(color: TechColors.surfaceMuted, borderRadius: TechRadius.mdAll),
            child: Row(children: [
              const Icon(Icons.event_outlined, size: 16, color: TechColors.textHint),
              const SizedBox(width: 6),
              const Text('Now: ', style: TechText.caption),
              Expanded(
                child: Text(widget.currentWhen,
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
              ),
            ]),
          ),
          const SizedBox(height: TechSpace.md),
          body,
          const SizedBox(height: TechSpace.lg),
          TechButton(
            icon: Icons.event_repeat_rounded,
            label: selected == null
                ? 'Pick a new time'
                : 'Move to ${_longDay(day!.date)} · ${selected['label']}',
            onPressed: selected == null
                ? null
                : () => Navigator.pop(context, _RescheduleChoice(
                      (selected['available_slot_id'] as num).toInt(),
                      '${_longDay(day!.date)} · ${selected['label']}',
                    )),
          ),
        ]),
      ),
    );
  }
}
