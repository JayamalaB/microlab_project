import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

/// Assigned / Completed / Pending / Rescheduled summary (today's numbers) for
/// the technician home screen. Same source as the Profile tab's summary.
/// Bump [refreshTick] to reload.
class TechSummaryCards extends StatefulWidget {
  final int refreshTick;
  const TechSummaryCards({super.key, this.refreshTick = 0});

  @override
  State<TechSummaryCards> createState() => _TechSummaryCardsState();
}

class _TechSummaryCardsState extends State<TechSummaryCards> {
  bool _loading = true;
  int _assigned = 0, _completed = 0, _pending = 0, _rescheduled = 0;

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

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final techId = prefs.getInt('user_id') ?? 0;
      final token = prefs.getString('auth_token') ?? '';
      if (techId == 0) return;
      final res = await http
          .get(
            Uri.parse('${AppConstants.serverUrl}/api/technicians/$techId/profile?period=today'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;
      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final s = body['stats'] as Map<String, dynamic>? ?? {};
        int n(String k) => int.tryParse('${s[k] ?? 0}') ?? 0;
        setState(() {
          _assigned = n('assigned_today');
          _completed = n('completed_today');
          _pending = n('pending_today');
          _rescheduled = n('rescheduled');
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
    return Row(children: [
      Expanded(
        child: _Card(
            label: 'Assigned',
            value: v ?? '$_assigned',
            icon: Icons.calendar_today_outlined,
            color: AppColors.brandGreen),
      ),
      gap(),
      Expanded(
        child: _Card(
            label: 'Completed',
            value: v ?? '$_completed',
            icon: Icons.check_circle_outline,
            color: TechColors.info),
      ),
      gap(),
      Expanded(
        child: _Card(
            label: 'Pending',
            value: v ?? '$_pending',
            icon: Icons.pending_outlined,
            color: TechColors.warning),
      ),
      gap(),
      Expanded(
        child: _Card(
            label: 'Rescheduled',
            value: v ?? '$_rescheduled',
            icon: Icons.update_rounded,
            color: const Color(0xFF1565C0)),
      ),
    ]);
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
