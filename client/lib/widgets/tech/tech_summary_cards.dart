import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

/// Summary cards (Assigned / Completed / Pending / Rescheduled) with a period
/// filter for the technician Home screen. Bump [refreshTick] to reload.
class TechSummaryCards extends StatefulWidget {
  final int refreshTick;
  const TechSummaryCards({super.key, this.refreshTick = 0});

  @override
  State<TechSummaryCards> createState() => _TechSummaryCardsState();
}

class _TechSummaryCardsState extends State<TechSummaryCards> {
  bool _loading = true;
  int _assigned = 0, _completed = 0, _pending = 0, _rescheduled = 0, _totalDone = 0;

  String _period = 'today';
  static const _periods = {
    'all':        'All Time',
    'today':      'Today',
    'this_week':  'This Week',
    'last_week':  'Last Week',
    'this_month': 'This Month',
    'last_month': 'Last Month',
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TechSummaryCards old) {
    super.didUpdateWidget(old);
    if (old.refreshTick != widget.refreshTick) _load();
  }

  Future<void> _setPeriod(String p) async {
    if (p == _period) return;
    setState(() { _period = p; _loading = true; });
    await _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final techId = prefs.getInt('user_id') ?? 0;
      final token = prefs.getString('auth_token') ?? '';
      if (techId == 0) return;
      final res = await http
          .get(
            Uri.parse('${AppConstants.serverUrl}/api/technicians/$techId/profile?period=$_period'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;
      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final s = body['stats'] as Map<String, dynamic>? ?? {};
        int n(String k) => int.tryParse('${s[k] ?? 0}') ?? 0;
        setState(() {
          _assigned    = n('assigned_today');
          _completed   = n('completed_today');
          _pending     = n('pending_today');
          _rescheduled = n('rescheduled');
          _totalDone   = n('total_done');
        });
      }
    } catch (_) {
      // keep last numbers
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = _loading ? '–' : null;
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
        if (_loading)
          const TechLoadingState(label: 'Loading summary…')
        else ...[
          Row(children: [
            Expanded(
              child: _Card(
                label: 'Assigned',
                value: v ?? '$_assigned',
                icon: Icons.calendar_today_outlined,
                color: AppColors.brandGreen,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Completed',
                value: v ?? '$_completed',
                icon: Icons.check_circle_outline,
                color: TechColors.info,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Pending',
                value: v ?? '$_pending',
                icon: Icons.pending_outlined,
                color: TechColors.warning,
              ),
            ),
            gap(),
            Expanded(
              child: _Card(
                label: 'Rescheduled',
                value: v ?? '$_rescheduled',
                icon: Icons.update_rounded,
                color: const Color(0xFF1565C0),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            const Icon(Icons.star_outline_rounded, size: 16, color: Color(0xFF6A1B9A)),
            const SizedBox(width: 6),
            Text('All-time completed: $_totalDone',
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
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
