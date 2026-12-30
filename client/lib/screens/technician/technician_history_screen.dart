import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/models/technician_booking.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/skeleton_loader.dart' show SkeletonBox;
import 'package:microlab/widgets/tech/tech_widgets.dart';

class TechnicianHistoryScreen extends StatefulWidget {
  final String mobile;
  final bool embedded;
  /// Bumped by the Dashboard each time the History tab is opened.
  final int refreshTick;
  /// Bumped by the Dashboard when a job is finished or moved: the next opening
  /// of the tab always reloads.
  final int outdatedTick;
  const TechnicianHistoryScreen(
      {super.key, required this.mobile, this.embedded = false, this.refreshTick = 0, this.outdatedTick = 0});

  @override
  State<TechnicianHistoryScreen> createState() =>
      _TechnicianHistoryScreenState();
}

class _TechnicianHistoryScreenState extends State<TechnicianHistoryScreen> {
  List<TechnicianBooking> _history = [];
  bool _loading = true;
  String? _error;
  int _activeTab = 0; // 0 = Completed, 1 = Rescheduled, 2 = Cancelled
  DateTime? _dateFilter; // one exact day (header ≡ button); overrides _range
  String _range = 'All Time';

  static const _ranges = ['All Time', 'Today', 'This Week', 'Last Week', 'This Month', 'Last Month'];

  // "Completed" = Handed to Lab (server HISTORY_DONE_STATUSES); completed /
  // all_collected are finished jobs from older app builds.
  static const _completedStatuses = {
    'handed_to_lab', 'handed_to_lab_pending', 'completed', 'all_collected',
  };

  // Quick period filter. Weeks run Monday–Sunday.
  bool _inRange(DateTime d) {
    if (_range == 'All Time') return true;
    final now   = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day   = DateTime(d.year, d.month, d.day);
    final weekStart = today.subtract(Duration(days: today.weekday - 1));
    switch (_range) {
      case 'Today':
        return day == today;
      case 'This Week':
        return !day.isBefore(weekStart) && !day.isAfter(today);
      case 'Last Week':
        final lastStart = weekStart.subtract(const Duration(days: 7));
        return !day.isBefore(lastStart) && day.isBefore(weekStart);
      case 'This Month':
        return d.year == now.year && d.month == now.month;
      case 'Last Month':
        final last = DateTime(now.year, now.month - 1); // handles January
        return d.year == last.year && d.month == last.month;
    }
    return true;
  }

  bool _matchesFilter(TechnicianBooking b) =>
      _dateFilter != null ? _sameDay(b.date, _dateFilter!) : _inRange(b.date);

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  @override
  void didUpdateWidget(covariant TechnicianHistoryScreen old) {
    super.didUpdateWidget(old);
    if (widget.outdatedTick != old.outdatedTick) _loadedAt = null;
    if (widget.refreshTick != old.refreshTick) _reloadOnOpen();
  }

  // Opening the tab again and again must not send a request each time: not
  // while one is running, nor within a few seconds of the last good one.
  static const _reopenGap = Duration(seconds: 10);
  DateTime? _loadedAt;
  bool _running = false;
  int? _runningFor; // outdatedTick when the running load began

  void _reloadOnOpen() {
    final at = _loadedAt;
    if (_running && _runningFor == widget.outdatedTick) return; // brings it
    if (!_running && (at != null && DateTime.now().difference(at) < _reopenGap)) return;
    _loadHistory();
  }

  bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  String _formatDateShort(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${d.day} ${months[d.month]} ${d.year}';
  }

  Future<void> _pickDateFilter() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _dateFilter ?? now,
      firstDate: DateTime(now.year - 5),
      lastDate: now,
      helpText: 'FILTER BY DATE',
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
            primary: AppColors.brandGreen, onPrimary: Colors.white, surface: Colors.white,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null) setState(() => _dateFilter = picked);
  }

  // Reloads keep the list on screen (utils/refresh_helper.dart): the
  // skeleton and the error screen are for the first load only.
  bool _loadedOnce = false;
  final _refresh = KeepDataRefresh();

  // One request at a time, so an old reply never replaces a newer one. Asked
  // for while one is running, one more runs after it.
  Future<void> _loadHistory() => _queue.request();
  late final _queue = RefreshQueue(_runLoad);

  Future<void> _runLoad() async {
    if (!mounted) return;
    if (KeepDataRefresh.fullLoading(hasData: _loadedOnce)) {
      setState(() { _loading = true; _error = null; });
    }
    _running = true;
    final loadingFor = _runningFor = widget.outdatedTick;
    final ok = await _refresh.run(
      context: context,
      hasData: _loadedOnce,
      load: _fetchHistory,
      onEmptyError: (e) {
        debugPrint('🔴 [HISTORY] EXCEPTION type=${e.runtimeType} msg=$e');
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = e is _SessionMissing
              ? 'Session expired. Please login again.'
              : e is RefreshFailed
              ? 'We couldn\'t load your job history. Please try again.'
              : 'We couldn\'t load your job history. ${AppMessages.friendlyError(e)}';
        });
      },
    );
    _running = false;
    // Still out of date if a job was finished while this ran.
    if (ok && mounted && loadingFor == widget.outdatedTick) _loadedAt = DateTime.now();
  }

  Future<void> _fetchHistory() async {
    {
      final prefs  = await SharedPreferences.getInstance();
      final techId = prefs.getInt('user_id') ?? 0;
      final token  = prefs.getString('auth_token') ?? '';

      debugPrint('🔵 [HISTORY] techId=$techId token=${token.isEmpty ? "EMPTY" : token.substring(0, token.length.clamp(0, 12))}...');

      if (techId == 0) {
        debugPrint('🔴 [HISTORY] techId=0 → session expired');
        throw const _SessionMissing();
      }

      final url = '${AppConstants.serverUrl}/api/technicians/$techId/history';
      debugPrint('🔵 [HISTORY] GET $url');

      final res = await ApiService.authClient.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 10));

      debugPrint('🔵 [HISTORY] status=${res.statusCode} bodyLen=${res.body.length}');
      debugPrint('🔵 [HISTORY] body=${res.body.substring(0, res.body.length.clamp(0, 300))}');

      if (!mounted) return;

      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final rows = body['data'] as List<dynamic>? ?? [];
        debugPrint('✅ [HISTORY] rows=${rows.length}');

        setState(() {
          _history = rows.where((r) {
            // Same rule as the server and the Profile Summary: only finished
            // (handed to lab or later), rescheduled and cancelled jobs.
            // Anything else (an in-progress job from an older server) is not
            // history — it is on the Dashboard.
            final s = (r as Map<String, dynamic>)['collection_status'] as String? ?? '';
            return _completedStatuses.contains(s) || s == 'rescheduled' || s == 'cancelled';
          }).map((r) {
            final map    = r as Map<String, dynamic>;
            final rawStatus = map['collection_status'] as String? ?? '';
            final status = _completedStatuses.contains(rawStatus)
                ? 'Completed'
                : rawStatus == 'rescheduled'
                    ? 'Rescheduled'
                    : 'Cancelled';
            // Rescheduled rows: where the customer moved it to ("YYYY-MM-DD").
            final newDateStr = map['new_date'] as String?;
            final movedAt    = map['rescheduled_at'] as String?;
            final dateStr = (map['collection_date'] ?? map['assigned_at'] ?? map['collected_at']) as String?;
            // Parse as UTC then convert to local so IST dates don't shift back one day
            final date    = dateStr != null
                ? (DateTime.tryParse(dateStr)?.toLocal() ?? DateTime.now())
                : DateTime.now();

            return TechnicianBooking(
              id:                 'BK${map['booking_id'] ?? ''}',
              bookingRef:         map['booking_ref']?.toString(),
              referenceNo:        map['reference_no']       as String?,
              collectionNotes:    map['collection_notes']   as String?,
              customerName:       (map['patient_name']       as String? ?? 'Patient').toUpperCase(),
              customerPhone:      map['patient_mobile']     as String? ?? '',
              address:            map['collection_address'] as String? ?? '',
              city:               map['city']               as String? ?? '',
              pincode:            map['postal_code']        as String? ?? '',
              date:               date,
              timeSlot:           (map['slot_time_formatted'] as String?) ??
                                  (map['slot_label']          as String?) ?? '—',
              testNames:          const [],
              mode:               'Home Collection',
              status:             status,
              serviceChargePaid:  0,
              testsTotal:         double.tryParse(map['amount_paid']?.toString() ?? '') ?? 0,
              assignedAt:         date,
              rescheduledToDate:  newDateStr != null ? DateTime.tryParse(newDateStr) : null,
              rescheduledToSlot:  map['new_slot_label'] as String?,
              rescheduledAt:      movedAt != null ? DateTime.tryParse(movedAt)?.toLocal() : null,
              rescheduledBy:      map['rescheduled_by'] as String?,
            );
          }).toList();
          _loading = false;
          _error = null;
          _loadedOnce = true;
        });
      } else {
        debugPrint('🔴 [HISTORY] non-200 status=${res.statusCode} body=${res.body.substring(0, res.body.length.clamp(0, 200))}');
        throw RefreshFailed('HTTP ${res.statusCode}');
      }
    }
  }

  String _formatDate(DateTime d) {
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    const days   = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    return '${days[d.weekday - 1]}, ${d.day} ${months[d.month]} ${d.year}';
  }

  @override
  Widget build(BuildContext context) {
    var completed = _history.where((b) => b.status == 'Completed').toList();
    var rescheduled = _history.where((b) => b.status == 'Rescheduled').toList();
    var cancelled = _history.where((b) => b.status == 'Cancelled').toList();
    completed   = completed.where(_matchesFilter).toList();
    rescheduled = rescheduled.where(_matchesFilter).toList();
    cancelled   = cancelled.where(_matchesFilter).toList();
    // Tab order: 0 Completed · 1 Rescheduled · 2 Cancelled.
    final tabLists = [completed, rescheduled, cancelled];

    Widget body;
    if (_error != null) {
      body = PullToRefresh(
        onRefresh: _loadHistory,
        color: AppColors.brandGreen,
        child: TechErrorState(
          title: "Couldn't load history",
          message: _error!,
          retryLabel: 'Retry',
          onRetry: _loadHistory,
        ),
      );
    } else {
      body = Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: TechRadius.lgAll,
                    border: Border.all(color: TechColors.border),
                  ),
                  child: Row(children: [
                    Expanded(
                      child: _HistoryTabButton(
                        label: 'Completed',
                        count: _loading ? null : completed.length,
                        icon: Icons.check_circle_outline_rounded,
                        selected: _activeTab == 0,
                        onTap: () => setState(() => _activeTab = 0),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _HistoryTabButton(
                        label: 'Rescheduled',
                        count: _loading ? null : rescheduled.length,
                        icon: Icons.update_rounded,
                        selected: _activeTab == 1,
                        onTap: () => setState(() => _activeTab = 1),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _HistoryTabButton(
                        label: 'Cancelled',
                        count: _loading ? null : cancelled.length,
                        icon: Icons.cancel_outlined,
                        selected: _activeTab == 2,
                        onTap: () => setState(() => _activeTab = 2),
                      ),
                    ),
                  ]),
                ),
              ],
            ),
          ),
          // Period chips (same look as the customer My Bookings filter). A day
          // picked with the header ≡ button shows first as its own chip and
          // overrides the period until cleared; tapping a period clears it.
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(children: [
              if (_dateFilter != null)
                _PeriodChip(
                  label: _formatDateShort(_dateFilter!),
                  icon: Icons.event_outlined,
                  selected: true,
                  trailingClose: true,
                  onTap: () => setState(() => _dateFilter = null),
                ),
              for (final r in _ranges)
                _PeriodChip(
                  label: r,
                  selected: _dateFilter == null && _range == r,
                  onTap: () => setState(() { _range = r; _dateFilter = null; }),
                ),
            ]),
          ),
          Expanded(
            child: ColoredBox(
              color: AppColors.background,
              child: _loading
                  ? const TechJobListSkeleton(label: 'Loading history', actions: 1)
                  : _BookingList(
                bookings: tabLists[_activeTab.clamp(0, 2)],
                formatDate: _formatDate,
                onRefresh: _loadHistory,
                filtered: _dateFilter != null || _range != 'All Time',
              ),
            ),
          ),
        ],
      );
    }

    if (widget.embedded) {
      return Column(
        children: [
          Container(
            color: AppColors.brandGreen,
            padding: EdgeInsets.fromLTRB(
                16, MediaQuery.of(context).padding.top + 14, 16, 16),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.history_rounded, color: Colors.white, size: 19),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('History',
                          style: TextStyle(
                              color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                      SizedBox(height: 2),
                      Text('Completed, Rescheduled & Cancelled',
                          style: TextStyle(color: Colors.white70, fontSize: 11.5)),
                    ],
                  ),
                ),
                if (!_loading)
                  Material(
                    color: Colors.white.withValues(alpha: 0.18),
                    borderRadius: TechRadius.mdAll,
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _pickDateFilter,
                      child: Tooltip(
                        message: 'Filter by date',
                        child: SizedBox(
                          width: 44,
                          height: 44,
                          child: Icon(Icons.filter_list_rounded,
                              color: _dateFilter != null ? Colors.white : Colors.white70, size: 22),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(child: body),
        ],
      );
    }

    return TechThemeScope(
      child: Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.brandGreen,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 20),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('History',
            style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
        actions: [
          if (!_loading)
            IconButton(
              icon: const Icon(Icons.refresh_rounded, color: Colors.white70),
              tooltip: 'Reload history',
              onPressed: _loadHistory,
            ),
        ],
      ),
      body: body,
      ),
    );
  }
}

// ─── Booking List ─────────────────────────────────────────────────────────────

class _SessionMissing extends RefreshFailed {
  const _SessionMissing() : super('no technician id');
}

class _BookingList extends StatelessWidget {
  final List<TechnicianBooking> bookings;
  final String Function(DateTime) formatDate;
  final Future<void> Function() onRefresh;
  final bool filtered; // a date or period filter is on

  const _BookingList(
      {required this.bookings, required this.formatDate, required this.onRefresh, required this.filtered});

  @override
  Widget build(BuildContext context) {
    if (bookings.isEmpty) {
      return RefreshIndicator(
        onRefresh: onRefresh,
        color: AppColors.brandGreen,
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: SizedBox(
            height: 400,
            child: TechEmptyState(
              icon: Icons.history_outlined,
              title: filtered ? 'No records for this period' : 'No records yet',
              message: filtered ? 'Choose All Time to see every record.' : 'Pull down to refresh.',
            ),
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: onRefresh,
      color: AppColors.brandGreen,
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(TechSpace.lg, TechSpace.lg, TechSpace.lg, 32),
        itemCount: bookings.length,
        itemBuilder: (_, i) => _HistoryCard(
          booking: bookings[i],
          formatDate: formatDate,
          onView: () => showModalBottomSheet(
            context: context,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (_) => _TechHistoryDetailSheet(booking: bookings[i]),
          ),
          onCall: () => launchUrl(Uri.parse('tel:+91${bookings[i].customerPhone}')),
        ),
      ),
    );
  }
}

// ─── History Detail Sheet ─────────────────────────────────────────────────────

class _TechHistoryDetailSheet extends StatefulWidget {
  final TechnicianBooking booking;
  const _TechHistoryDetailSheet({required this.booking});

  @override
  State<_TechHistoryDetailSheet> createState() => _TechHistoryDetailSheetState();
}

class _TechHistoryDetailSheetState extends State<_TechHistoryDetailSheet> {
  List<Map<String, dynamic>> _items = [];
  bool _itemsLoading = true;
  // Sample-collection proof photo — same source (ip_booking_documents,
  // file_description='collection_proof') and API call as the live Manage
  // Booking screen's "Sample Collection Photo" section; this just displays
  // it read-only here for a past booking.
  String? _collectionProofUrl;
  bool _collectionProofLoading = true;
  // A failed load says so, with Retry, instead of "nothing here".
  bool _itemsFailed = false;
  bool _proofFailed = false;

  TechnicianBooking get b => widget.booking;

  int get _bookingId {
    final rawId = b.id.startsWith('BK') ? b.id.substring(2) : b.id;
    return int.tryParse(rawId) ?? 0;
  }

  @override
  void initState() {
    super.initState();
    _fetchItems();
    _fetchCollectionProof();
  }

  // "Collected" (green), or "Not collected · <reason>" (amber) for a test the
  // technician left pending with a reason. Nothing for a test never marked.
  List<Widget> _sampleStatusLine(Map<String, dynamic> item) {
    final s = item['item_status']?.toString().trim().toLowerCase() ?? '';
    final reason = item['pending_reason']?.toString().trim() ?? '';
    final collected = s == 'collected' || s == 'completed';
    if (!collected && reason.isEmpty) return const [];
    return [
      const SizedBox(height: 3),
      Row(children: [
        Icon(collected ? Icons.check_circle_rounded : Icons.info_outline_rounded,
            size: 14, color: collected ? TechColors.success : TechColors.warning),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            collected ? 'Collected' : 'Not collected · $reason',
            style: TechText.caption.copyWith(
              fontWeight: FontWeight.w600,
              color: collected ? TechColors.success : TechColors.warning,
            ),
          ),
        ),
      ]),
    ];
  }

  Future<void> _fetchItems() async {
    final bookingId = _bookingId;
    if (bookingId == 0) {
      if (mounted) setState(() => _itemsLoading = false);
      return;
    }
    setState(() { _itemsLoading = true; _itemsFailed = false; });
    try {
      final items = await ApiService.getBookingItemsOrThrow(bookingId);
      if (mounted) setState(() { _items = items; _itemsLoading = false; });
    } catch (_) {
      if (mounted) setState(() { _itemsLoading = false; _itemsFailed = true; });
    }
  }

  Future<void> _fetchCollectionProof() async {
    final bookingId = _bookingId;
    if (bookingId == 0) {
      if (mounted) setState(() => _collectionProofLoading = false);
      return;
    }
    setState(() { _collectionProofLoading = true; _proofFailed = false; });
    try {
      final doc = await ApiService.getCollectionProofPhotoOrThrow(bookingId);
      if (mounted) {
        setState(() {
          _collectionProofUrl     = doc?['file_path'] as String?;
          _collectionProofLoading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() { _collectionProofLoading = false; _proofFailed = true; });
    }
  }

  void _viewCollectionProof() {
    final url = _collectionProofUrl;
    if (url == null) return;
    Navigator.push(context, MaterialPageRoute(builder: (_) => Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: const IconThemeData(color: Colors.white),
        title: const Text('Collection Photo', style: TextStyle(color: Colors.white, fontSize: 14)),
      ),
      body: Center(
        child: InteractiveViewer(
          maxScale: 5.0,
          child: Image.network(
            url,
            fit: BoxFit.contain,
            loadingBuilder: (_, child, progress) =>
                progress == null ? child : const CircularProgressIndicator(color: Colors.white),
            errorBuilder: (_, __, ___) =>
                const Icon(Icons.broken_image, color: Colors.white54, size: 48),
          ),
        ),
      ),
    )));
  }

  String _fmt(DateTime d) {
    const m = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    const w = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    return '${w[d.weekday - 1]}, ${d.day} ${m[d.month]} ${d.year}';
  }

  // "15 Nov, 09:12 PM"
  String _fmtStamp(DateTime d) {
    const m = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    final h12 = ((d.hour + 11) % 12) + 1;
    final mm  = d.minute.toString().padLeft(2, '0');
    return '${d.day} ${m[d.month]}, ${h12.toString().padLeft(2, '0')}:$mm ${d.hour < 12 ? 'AM' : 'PM'}';
  }

  double get _testsTotal => _items.isEmpty
      ? b.testsTotal
      : _items.fold(0.0, (s, i) => s + (double.tryParse(i['price']?.toString() ?? '0') ?? 0));

  @override
  Widget build(BuildContext context) {
    final isCompleted = b.status == 'Completed';
    final isRescheduled = b.status == 'Rescheduled';
    final movedTo = _movedToLabel(b, _fmt);
    final when = b.timeSlot.isNotEmpty && b.timeSlot != '—' ? '${_fmt(b.date)} · ${b.timeSlot}' : _fmt(b.date);

    return TechThemeScope(
      child: Align(
      alignment: Alignment.bottomCenter,
      child: Container(
      decoration: const BoxDecoration(
        color: AppColors.white,
        borderRadius: TechRadius.sheetTop,
      ),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.88,
        maxWidth: TechSize.sheetMaxWidth,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Handle
          const TechSheetHandleBar(),

          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(TechSpace.gutter, 0, TechSpace.gutter, TechSpace.md),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('Booking Details', style: TechText.sheetTitle),
                  if (b.numbersLabel.isNotEmpty)
                    Text(b.numbersLabel, style: TechText.bodySecondary),
                ]),
              ),
              TechStatusChip(
                label: b.status,
                icon: isCompleted
                    ? Icons.check_rounded
                    : isRescheduled ? Icons.update_rounded : Icons.close_rounded,
                tone: isCompleted
                    ? TechTone.success
                    : isRescheduled ? TechTone.info : TechTone.error,
              ),
            ]),
          ),
          const Divider(height: 1),

          // Scrollable content
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(TechSpace.gutter, TechSpace.lg, TechSpace.gutter,
                  MediaQuery.of(context).padding.bottom + 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [

                  // Appointment
                  _HDetailSection(title: 'Appointment', rows: [
                    _HDetailRow(Icons.person_outline, 'Customer', b.customerName),
                    if (isRescheduled) ...[
                      // The appointment this technician had, and where it went.
                      _HDetailRow(Icons.event_busy_outlined, 'Was', when),
                      if (movedTo != null)
                        _HDetailRow(Icons.arrow_forward_rounded, 'Moved to', movedTo),
                      if (b.rescheduledAt != null)
                        _HDetailRow(Icons.update_rounded, 'Rescheduled on', _fmtStamp(b.rescheduledAt!)),
                      if (_rescheduledByLabel(b).isNotEmpty)
                        _HDetailRow(Icons.person_pin_outlined, 'Rescheduled',
                            b.rescheduledBy == 'technician' ? 'By you' : 'By the customer'),
                    ] else ...[
                      _HDetailRow(Icons.event_outlined, 'Date', _fmt(b.date)),
                      _HDetailRow(Icons.schedule_outlined, 'Time', b.timeSlot),
                    ],
                    if (b.address.isNotEmpty)
                      _HDetailRow(Icons.home_outlined, 'Collection Address', b.address),
                    if (b.city.isNotEmpty || b.pincode.isNotEmpty)
                      _HDetailRow(Icons.location_on_outlined, 'Area',
                          [b.city, b.pincode].where((s) => s.isNotEmpty).join(', ')),
                  ]),

                  const SizedBox(height: 16),

                  // Tests & Packages
                  Text(
                    'Tests & Packages${_itemsLoading || _itemsFailed ? '' : ' (${_items.length})'}',
                    style: TechText.sectionTitle,
                  ),
                  const SizedBox(height: TechSpace.sm),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: TechRadius.mdAll,
                      border: Border.all(color: TechColors.border),
                    ),
                    child: _itemsLoading
                        ? const TechTestRowsSkeleton(bordered: false)
                        : _itemsFailed
                            ? TechRetryBanner(message: "We couldn't load the tests.", onRetry: _fetchItems)
                        : _items.isEmpty
                            ? const Text('No test details available', style: TechText.bodySecondary)
                            : Column(
                                children: _items.map((item) => Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 6),
                                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    const Icon(Icons.science_outlined,
                                        size: 18, color: TechColors.brand),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                        Text(item['name']?.toString() ?? '',
                                            style: TechText.body),
                                        // Sample checklist: collected, or left
                                        // pending with the technician's reason.
                                        ..._sampleStatusLine(item),
                                      ]),
                                    ),
                                    Text(
                                      '₹${(double.tryParse(item['price']?.toString() ?? '0') ?? 0).toInt()}',
                                      style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: TechColors.textPrimary),
                                    ),
                                  ]),
                                )).toList(),
                              ),
                  ),

                  const SizedBox(height: 16),

                  // Collection Photo — read-only view of the proof photo
                  // captured (if any) during sample collection for this
                  // booking. Same data source as the live Manage Booking
                  // screen's "Sample Collection Photo" section.
                  const Text('Collection Photo', style: TechText.sectionTitle),
                  const SizedBox(height: TechSpace.sm),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: TechRadius.mdAll,
                      border: Border.all(color: TechColors.border),
                    ),
                    child: _collectionProofLoading
                        ? const Align(
                            alignment: Alignment.centerLeft,
                            child: TechShimmer(
                              label: 'Loading photo',
                              child: SkeletonBox(width: 56, height: 56, borderRadius: TechRadius.smAll),
                            ),
                          )
                        : _proofFailed
                            ? TechRetryBanner(message: "We couldn't load the photo.", onRetry: _fetchCollectionProof)
                        : _collectionProofUrl == null
                            ? const Text('No collection photo captured', style: TechText.bodySecondary)
                            : InkWell(
                                onTap: _viewCollectionProof,
                                borderRadius: TechRadius.smAll,
                                child: Row(children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Image.network(
                                      _collectionProofUrl!,
                                      width: 56, height: 56, fit: BoxFit.cover,
                                      loadingBuilder: (_, child, progress) => progress == null
                                          ? child
                                          : const SizedBox(
                                              width: 56, height: 56,
                                              child: Center(child: CircularProgressIndicator(
                                                  strokeWidth: 2, color: AppColors.brandGreen)),
                                            ),
                                      errorBuilder: (_, __, ___) => const SizedBox(
                                          width: 56, height: 56,
                                          child: Icon(Icons.broken_image, color: AppColors.textHint)),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  const Expanded(
                                    child: Text('Proof photo captured — tap to view', style: TechText.body),
                                  ),
                                  const Icon(Icons.chevron_right_rounded, size: 22, color: TechColors.textHint),
                                ]),
                              ),
                  ),

                  const SizedBox(height: 16),

                  // Payment
                  _HDetailSection(title: 'Payment', rows: [
                    _HDetailRow(Icons.receipt_outlined, 'Tests Total',
                        '₹${_testsTotal.toInt()}'),
                    if (b.serviceChargePaid > 0)
                      _HDetailRow(Icons.delivery_dining_outlined, 'Service Charge',
                          '₹${b.serviceChargePaid.toInt()}'),
                    _HDetailRow(
                      Icons.check_circle_outline,
                      isCompleted ? 'Collected' : 'Amount',
                      '₹${b.testsTotal.toInt()}',
                      valueBold: true,
                      valueColor: isCompleted ? AppColors.brandGreen : null,
                    ),
                  ]),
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

// ─── Status look (card + details sheet) ──────────────────────────────────────

const _rescheduledBlue = Color(0xFF1565C0);

Color _historyStatusColor(String status) => switch (status) {
      'Completed'   => TechColors.success,
      'Rescheduled' => _rescheduledBlue,
      _             => TechColors.error,
    };

IconData _historyStatusIcon(String status) => switch (status) {
      'Completed'   => Icons.check_circle_outline,
      'Rescheduled' => Icons.update_rounded,
      _             => Icons.cancel_outlined,
    };

/// "by you" / "by customer" for a rescheduled row ('' when unknown).
String _rescheduledByLabel(TechnicianBooking b) => switch (b.rescheduledBy) {
      'technician' => 'by you',
      'customer'   => 'by customer',
      _            => '',
    };

/// "Wed, 18 Nov 2026 · 10:00 AM" for a rescheduled row, or null.
String? _movedToLabel(TechnicianBooking b, String Function(DateTime) formatDate) {
  final d = b.rescheduledToDate;
  if (d == null) return null;
  final slot = b.rescheduledToSlot?.trim() ?? '';
  return slot.isEmpty ? formatDate(d) : '${formatDate(d)} · $slot';
}

// ─── History Card ─────────────────────────────────────────────────────────────

// Same layout as the Dashboard booking card: time box | name, call, ref,
// address, status pills | View. Tapping the card or View opens the details.
class _HistoryCard extends StatelessWidget {
  final TechnicianBooking booking;
  final String Function(DateTime) formatDate;
  final VoidCallback onView;
  final VoidCallback onCall;

  const _HistoryCard({
    required this.booking,
    required this.formatDate,
    required this.onView,
    required this.onCall,
  });

  // Short date for the time box: Today / Yesterday / Tomorrow / 3 Dec.
  String _shortDate(DateTime d) {
    final now = DateTime.now();
    final diff = DateTime(d.year, d.month, d.day)
        .difference(DateTime(now.year, now.month, now.day))
        .inDays;
    const months = ['','Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    if (diff == 0) return 'Today';
    if (diff == -1) return 'Yesterday';
    if (diff == 1) return 'Tomorrow';
    return d.year == now.year
        ? '${d.day} ${months[d.month]}'
        : '${d.day} ${months[d.month]} ${d.year}';
  }

  // Same rule as the Dashboard and Schedule cards.
  String _partOfDay(DateTime d, String timeSlot) {
    final match = RegExp(r'^(\d{1,2}):').firstMatch(timeSlot);
    int hour = d.hour;
    if (match != null) hour = int.tryParse(match.group(1)!) ?? d.hour;
    final upper = timeSlot.toUpperCase();
    if (match != null && upper.contains('PM') && hour != 12) hour += 12;
    if (match != null && upper.contains('AM') && hour == 12) hour = 0;
    if (hour < 12) return 'Morning';
    if (hour < 16) return 'Afternoon';
    if (hour < 20) return 'Evening';
    return 'Night';
  }

  @override
  Widget build(BuildContext context) {
    final isCompleted   = booking.status == 'Completed';
    final isRescheduled = booking.status == 'Rescheduled';
    final statusColor   = _historyStatusColor(booking.status);
    final totalCollected = booking.serviceChargePaid + booking.testsTotal;
    final movedTo = _movedToLabel(booking, formatDate);
    final ref = booking.numbersLabel;   // Booking No. · Ref No.
    final address = [booking.address, booking.city].where((s) => s.isNotEmpty).join(', ');
    final hasTime = booking.timeSlot.isNotEmpty && booking.timeSlot != '—';
    final by = _rescheduledByLabel(booking);
    final statusLabel = isCompleted
        ? 'Handed to Lab'
        : (isRescheduled && by.isNotEmpty ? 'Rescheduled $by' : booking.status);

    return Padding(
      padding: const EdgeInsets.only(bottom: TechSpace.md),
      child: Material(
        color: TechColors.brandSurface,
        shape: const RoundedRectangleBorder(
          borderRadius: TechRadius.lgAll,
          side: BorderSide(color: AppColors.brandGreenLight),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onView,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // ── Time box ──
              Container(
                width: 76,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(hasTime ? booking.timeSlot : '—',
                      maxLines: 2,
                      style: const TextStyle(
                          fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
                  if (hasTime) ...[
                    const SizedBox(height: 2),
                    Text(_partOfDay(booking.date, booking.timeSlot),
                        style: const TextStyle(fontSize: 10, color: AppColors.textSecondary)),
                  ],
                  const SizedBox(height: 4),
                  Text(_shortDate(booking.date),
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
                    const SizedBox(width: 6),
                    if (booking.customerPhone.isNotEmpty) _HCallButton(onTap: onCall),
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
                    _HPill(label: statusLabel, icon: _historyStatusIcon(booking.status), color: statusColor),
                    if (isCompleted && totalCollected > 0)
                      _HPill(
                          label: '₹${totalCollected.toInt()} collected',
                          icon: Icons.payments_outlined,
                          color: AppColors.brandGreen),
                  ]),
                  // Rescheduled: where it was moved to.
                  if (isRescheduled && movedTo != null) ...[
                    const SizedBox(height: 5),
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(Icons.arrow_forward_rounded, size: 13, color: statusColor),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text('Moved to $movedTo',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: statusColor)),
                      ),
                    ]),
                  ],
                ]),
              ),
              const SizedBox(width: 8),

              // ── Action ──
              SizedBox(width: 72, child: _HViewButton(onTap: onView)),
            ]),
          ),
        ),
      ),
    );
  }
}

// Round call button beside the customer name (same as the Dashboard card).
class _HCallButton extends StatelessWidget {
  final VoidCallback onTap;
  const _HCallButton({required this.onTap});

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

// Small coloured chip (status / amount), same as the Dashboard card.
class _HPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  const _HPill({required this.label, required this.icon, required this.color});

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

// Outlined "View" button, styled like the Dashboard card's Manage button.
class _HViewButton extends StatelessWidget {
  final VoidCallback onTap;
  const _HViewButton({required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: TechRadius.mdAll,
          side: BorderSide(color: TechColors.brand, width: 1.2),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: const SizedBox(
            height: TechSize.minTouch,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(Icons.visibility_outlined, size: 16, color: TechColors.brand),
              SizedBox(width: 4),
              Text('View',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: TechColors.brand)),
            ]),
          ),
        ),
      );
}

// ─── Period filter chip ──────────────────────────────────────────────────────

class _PeriodChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final bool trailingClose;

  const _PeriodChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.trailingClose = false,
  });

  @override
  Widget build(BuildContext context) {
    final fg = selected ? TechColors.brand : TechColors.textSecondary;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Semantics(
        button: true,
        selected: selected,
        label: trailingClose ? 'Clear date $label' : label,
        excludeSemantics: true,
        child: Material(
          color: selected ? TechColors.brandSurface : Colors.white,
          shape: StadiumBorder(side: BorderSide(color: selected ? TechColors.brand : TechColors.border)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (icon != null) ...[
                    Icon(icon, size: 15, color: fg),
                    const SizedBox(width: 5),
                  ],
                  Text(label,
                      style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                          color: fg)),
                  if (trailingClose) ...[
                    const SizedBox(width: 5),
                    Icon(Icons.close_rounded, size: 15, color: fg),
                  ],
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ─── History segmented tab button ────────────────────────────────────────────

// Three tabs share the row, so the count sits on its own line under the
// label and the whole thing scales down (never clips) on narrow phones.
class _HistoryTabButton extends StatelessWidget {
  final String label;
  final int? count; // null = not known yet
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _HistoryTabButton({
    required this.label,
    required this.count,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final fg = selected ? Colors.white : TechColors.textSecondary;
    return Semantics(
      button: true,
      selected: selected,
      label: count == null ? label : '$label, $count',
      excludeSemantics: true,
      child: Material(
        color: selected ? TechColors.brand : Colors.transparent,
        borderRadius: TechRadius.mdAll,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(icon, size: 16, color: fg),
                  const SizedBox(width: 4),
                  Text(count == null ? '–' : '$count',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: fg)),
                ]),
                const SizedBox(height: 1),
                Text(label,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: fg)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

// ─── Detail sheet helpers ─────────────────────────────────────────────────────

class _HDetailSection extends StatelessWidget {
  final String title;
  final List<_HDetailRow> rows;
  const _HDetailSection({required this.title, required this.rows});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: TechText.sectionTitle),
        const SizedBox(height: TechSpace.sm),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: TechRadius.mdAll,
            border: Border.all(color: TechColors.border),
          ),
          child: Column(
            children: rows.map((r) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(r.icon, size: 18, color: TechColors.textHint),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: Text(r.label, style: TechText.bodySecondary),
                ),
                Expanded(
                  flex: 3,
                  child: Text(r.value,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: r.valueBold ? FontWeight.w600 : FontWeight.w500,
                          color: r.valueColor ?? AppColors.textPrimary),
                      textAlign: TextAlign.end),
                ),
              ]),
            )).toList(),
          ),
        ),
      ],
    );
  }
}

class _HDetailRow {
  final IconData icon;
  final String label;
  final String value;
  final bool valueBold;
  final Color? valueColor;
  const _HDetailRow(this.icon, this.label, this.value,
      {this.valueBold = false, this.valueColor});
}
