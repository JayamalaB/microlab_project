import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

/// Summary cards (Assigned / Completed / Pending / Rescheduled) with a period
/// filter for the technician Home screen. Bump [refreshTick] to reload.
///
/// The period is owned by the parent ([period] / [onPeriodChanged]) because the
/// same filter also picks the booking cards under the summary.
class TechSummaryCards extends StatefulWidget {
  final int refreshTick;
  final String period;
  final ValueChanged<String> onPeriodChanged;
  const TechSummaryCards({
    super.key,
    this.refreshTick = 0,
    required this.period,
    required this.onPeriodChanged,
  });

  static const periods = {
    'all':        'All Time',
    'today':      'Today',
    'tomorrow':   'Tomorrow',
    'yesterday':  'Yesterday',
    'this_week':  'This Week',
    'last_week':  'Last Week',
    'this_month': 'This Month',
    'last_month': 'Last Month',
  };

  /// Inclusive date range of [period] (dates only, device = IST), the same
  /// rules as the server's summary: weeks run Mon–Sun. null = All Time.
  static DateTimeRange? rangeOf(String period, [DateTime? now]) {
    final t = now ?? DateTime.now();
    final y = t.year, m = t.month, d = t.day;
    final monday = d - (t.weekday - 1);
    DateTimeRange r(DateTime from, DateTime to) => DateTimeRange(start: from, end: to);
    switch (period) {
      case 'all':        return null;
      case 'tomorrow':   return r(DateTime(y, m, d + 1), DateTime(y, m, d + 1)); // jobs booked ahead
      case 'yesterday':  return r(DateTime(y, m, d - 1), DateTime(y, m, d - 1));
      case 'this_week':  return r(DateTime(y, m, monday), DateTime(y, m, d));
      case 'last_week':  return r(DateTime(y, m, monday - 7), DateTime(y, m, monday - 1));
      case 'this_month': return r(DateTime(y, m, 1), DateTime(y, m, d));
      case 'last_month': return r(DateTime(y, m - 1, 1), DateTime(y, m, 0));
      default:           return r(DateTime(y, m, d), DateTime(y, m, d));
    }
  }

  @override
  State<TechSummaryCards> createState() => _TechSummaryCardsState();
}

class _TechSummaryCardsState extends State<TechSummaryCards> {
  bool _loading = true;
  bool _failed = false;   // the last load failed
  String? _loadedPeriod;  // the period the numbers below belong to
  int _assigned = 0, _completed = 0, _pending = 0, _rescheduled = 0, _totalDone = 0;
  int _loadSeq = 0; // a slow answer for an older period must not overwrite

  String get _period => widget.period;
  static const _periods = TechSummaryCards.periods;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TechSummaryCards old) {
    super.didUpdateWidget(old);
    if (old.period != widget.period) {
      _loading = true;
      _failed = false;
      _load();
    } else if (old.refreshTick != widget.refreshTick) {
      _load();
    }
  }

  void _setPeriod(String p) {
    if (p != _period) widget.onPeriodChanged(p);
  }

  void _retry() {
    setState(() { _loading = true; _failed = false; });
    _load();
  }

  // A failure keeps the numbers of this period; without any, the cards give
  // way to a message, so zeros or another period's numbers are never shown.
  Future<void> _load() async {
    final seq = ++_loadSeq;
    final period = _period;
    var ok = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final techId = prefs.getInt('user_id') ?? 0;
      final token = prefs.getString('auth_token') ?? '';
      if (techId == 0) return;
      final res = await http
          .get(
            Uri.parse('${AppConstants.serverUrl}/api/technicians/$techId/profile?period=$period'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 8));
      if (!mounted || seq != _loadSeq) return;
      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final s = body['stats'] as Map<String, dynamic>?;
        if (s == null) return;
        int n(String k) => int.tryParse('${s[k] ?? 0}') ?? 0;
        setState(() {
          _assigned    = n('assigned_today');
          _completed   = n('completed_today');
          _pending     = n('pending_today');
          _rescheduled = n('rescheduled');
          _totalDone   = n('total_done');
          _loadedPeriod = period;
        });
        ok = true;
      }
    } catch (_) {
      // reported below
    } finally {
      if (mounted && seq == _loadSeq) setState(() { _loading = false; _failed = !ok; });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasNumbers = _loadedPeriod == _period;
    Widget gap() => const SizedBox(width: 6);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Header: "Summary" label + period filter
        Row(children: [
          const Text('Summary',
              style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
          const Spacer(),
          PopupMenuButton<String>(
            tooltip: 'Summary period',
            initialValue: _period,
            onSelected: _setPeriod,
            position: PopupMenuPosition.under,
            shape: const RoundedRectangleBorder(borderRadius: TechRadius.mdAll),
            itemBuilder: (_) => [
              for (final e in _periods.entries)
                PopupMenuItem<String>(
                  value: e.key,
                  height: 44,
                  child: Row(children: [
                    SizedBox(
                      width: 22,
                      child: e.key == _period
                          ? const Icon(Icons.check_rounded, size: 18, color: TechColors.brand)
                          : null,
                    ),
                    const SizedBox(width: 6),
                    Text(e.value,
                        style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: e.key == _period ? FontWeight.w700 : FontWeight.w500,
                            color: e.key == _period ? TechColors.brand : TechColors.textPrimary)),
                  ]),
                ),
            ],
            child: Container(
              constraints: const BoxConstraints(minHeight: 36),
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              decoration: BoxDecoration(
                color: TechColors.brandSurface,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: AppColors.brandGreenLight),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.calendar_month_outlined, size: 15, color: TechColors.brand),
                const SizedBox(width: 6),
                Text(_periods[_period] ?? 'Today',
                    style: const TextStyle(
                        fontSize: 12.5, fontWeight: FontWeight.w700, color: TechColors.brand)),
                const Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: TechColors.brand),
              ]),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        if (_loading && !hasNumbers)
          const TechSummarySkeleton()
        else if (!hasNumbers)
          TechRetryBanner(message: "We couldn't load the summary.", onRetry: _retry)
        else ...[
          Row(children: [
            Expanded(
              child: _Card(
                label: 'Assigned',
                value: '$_assigned',
                icon: Icons.calendar_today_outlined,
                color: AppColors.brandGreen,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Completed',
                value: '$_completed',
                icon: Icons.check_circle_outline,
                color: TechColors.info,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Pending',
                value: '$_pending',
                icon: Icons.pending_outlined,
                color: TechColors.warning,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Rescheduled',
                value: '$_rescheduled',
                icon: Icons.update_rounded,
                color: const Color(0xFF1565C0),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            const Icon(Icons.star_outline_rounded, size: 16, color: Color(0xFF6A1B9A)),
            const SizedBox(width: 6),
            Expanded(
              child: Text('All-time completed: $_totalDone',
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
            ),
          ]),
          // These numbers are from an earlier load.
          if (_failed)
            Row(children: [
              const Icon(Icons.error_outline_rounded, size: 16, color: TechColors.warning),
              const SizedBox(width: 6),
              const Expanded(child: Text("Couldn't update the summary", style: TechText.caption)),
              TextButton(onPressed: _retry, child: const Text('Retry')),
            ]),
        ],
      ],
    );
  }
}

class _Card extends StatelessWidget {
  final String label, value;
  final IconData icon;
  final Color color;
  const _Card({required this.label, required this.value, required this.icon, required this.color});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: TechRadius.lgAll,
          border: Border.all(color: TechColors.border),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 16, color: color),
                const SizedBox(width: 5),
                Text(value,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700, color: TechColors.textPrimary)),
              ],
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(label, style: TechText.caption, maxLines: 1),
            ),
          ],
        ),
      );
}
