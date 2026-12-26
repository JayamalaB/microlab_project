import 'package:flutter/material.dart';
import 'package:microlab/theme/tech_theme.dart';
import 'package:microlab/widgets/tech/tech_buttons.dart';
import 'package:microlab/widgets/tech/tech_sheet.dart';

/// One test on the visit, as shown in the Sample Collected checklist.
class SampleChecklistItem {
  final int bookingId;
  final int bookingItemId;
  final String name;
  bool collected;
  String reason; // why it wasn't collected ('' when collected or not given)

  SampleChecklistItem({
    required this.bookingId,
    required this.bookingItemId,
    required this.name,
    required this.collected,
    this.reason = '',
  });

  SampleChecklistItem copy() => SampleChecklistItem(
      bookingId: bookingId, bookingItemId: bookingItemId, name: name,
      collected: collected, reason: reason);

  /// Collected, or left pending with a reason.
  bool get settled => collected || reason.trim().isNotEmpty;
}

/// The tests of one patient on the visit.
class SampleChecklistGroup {
  final String patientName;
  final List<SampleChecklistItem> items;
  const SampleChecklistGroup({required this.patientName, required this.items});
}

/// Reasons offered for a test left pending; "Other" asks for the technician's
/// own words.
const kSamplePendingReasons = ['Patient refused', 'Sample not possible'];
const _kOther = 'Other';

/// Opens the Sample Collected checklist: every test on the visit, each marked
/// Collected or Pending; a pending one needs a reason. Confirm is enabled only
/// when every test is settled. Returns the final state of every item (only
/// on Confirm), or null when closed.
Future<List<SampleChecklistItem>?> showSampleChecklistSheet({
  required BuildContext context,
  required List<SampleChecklistGroup> groups,
}) {
  return showModalBottomSheet<List<SampleChecklistItem>>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
    builder: (_) => TechThemeScope(
      child: TechSheetFrame(
        title: 'Confirm samples collected',
        subtitle: 'Mark each test. A test not collected needs a reason.',
        scrollable: false,
        padding: const EdgeInsets.fromLTRB(TechSpace.gutter, 0, TechSpace.gutter, TechSpace.md),
        child: _SampleChecklist(groups: groups),
      ),
    ),
  );
}

class _SampleChecklist extends StatefulWidget {
  final List<SampleChecklistGroup> groups;
  const _SampleChecklist({required this.groups});

  @override
  State<_SampleChecklist> createState() => _SampleChecklistState();
}

class _SampleChecklistState extends State<_SampleChecklist> {
  // Working copies — nothing changes outside until Confirm.
  late final List<SampleChecklistGroup> _groups = [
    for (final g in widget.groups)
      SampleChecklistGroup(patientName: g.patientName, items: [for (final i in g.items) i.copy()]),
  ];
  // Items whose "Other" reason box is open, with its text controller.
  final Map<SampleChecklistItem, TextEditingController> _other = {};

  Iterable<SampleChecklistItem> get _all => _groups.expand((g) => g.items);

  @override
  void initState() {
    super.initState();
    // A saved reason that isn't one of the presets is an "Other" reason.
    for (final i in _all) {
      if (!i.collected && i.reason.isNotEmpty && !kSamplePendingReasons.contains(i.reason)) {
        _other[i] = TextEditingController(text: i.reason);
      }
    }
  }

  @override
  void dispose() {
    for (final c in _other.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _setCollected(SampleChecklistItem i, bool v) => setState(() {
        i.collected = v;
        if (v) {
          i.reason = '';
          _other.remove(i)?.dispose();
        }
      });

  void _pickReason(SampleChecklistItem i, String r) => setState(() {
        if (r == _kOther) {
          final c = _other.putIfAbsent(i, () => TextEditingController());
          i.reason = c.text.trim();
        } else {
          _other.remove(i)?.dispose();
          i.reason = r;
        }
      });

  @override
  Widget build(BuildContext context) {
    final total = _all.length;
    final done = _all.where((i) => i.collected).length;
    final open = _all.where((i) => !i.settled).length;
    final canConfirm = total > 0 && open == 0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          Expanded(
            child: Text('$done of $total collected', style: TechText.cardTitle),
          ),
          TextButton.icon(
            onPressed: done == total ? null : () => setState(() {
              for (final i in _all) {
                _setCollected(i, true);
              }
            }),
            icon: const Icon(Icons.done_all_rounded, size: 18),
            label: const Text('Mark all collected'),
          ),
        ]),
        const SizedBox(height: TechSpace.sm),
        Flexible(
          child: Scrollbar(
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              children: [
                for (final g in _groups) ...[
                  if (_groups.length > 1)
                    Padding(
                      padding: const EdgeInsets.only(top: TechSpace.sm, bottom: 6),
                      child: Text(g.patientName, style: TechText.caption.copyWith(fontWeight: FontWeight.w700)),
                    ),
                  for (final i in g.items) _row(i),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: TechSpace.md),
        if (!canConfirm && total > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: TechSpace.sm),
            child: Text(
              '$open ${open == 1 ? 'test needs' : 'tests need'} to be marked collected, or a reason it wasn\'t.',
              textAlign: TextAlign.center,
              style: TechText.caption.copyWith(color: TechColors.warning),
            ),
          ),
        Row(children: [
          Expanded(
            child: TechButton.secondary(
              label: 'Cancel', compact: true,
              onPressed: () => Navigator.pop(context),
            ),
          ),
          const SizedBox(width: TechSpace.md),
          Expanded(
            child: TechButton(
              label: 'Confirm', compact: true,
              onPressed: canConfirm ? () => Navigator.pop(context, _all.toList()) : null,
            ),
          ),
        ]),
      ],
    );
  }

  Widget _row(SampleChecklistItem i) {
    final otherOpen = _other.containsKey(i);
    final selected = otherOpen ? _kOther : i.reason;
    return Container(
      margin: const EdgeInsets.only(bottom: TechSpace.sm),
      decoration: BoxDecoration(
        color: i.collected ? TechColors.brandSurface : Colors.white,
        borderRadius: TechRadius.mdAll,
        border: Border.all(
          color: i.collected ? TechColors.brand : (i.settled ? TechColors.border : TechColors.warning),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text(i.name,
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: TechColors.textPrimary)),
          ),
          const SizedBox(width: 8),
          SegmentedButton<bool>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: const [
              ButtonSegment(value: true, label: Text('Collected', style: TextStyle(fontSize: 12))),
              ButtonSegment(value: false, label: Text('Pending', style: TextStyle(fontSize: 12))),
            ],
            selected: {i.collected},
            onSelectionChanged: (s) => _setCollected(i, s.first),
          ),
        ]),
        if (!i.collected) ...[
          const SizedBox(height: 8),
          const Text('Why not collected?', style: TechText.caption),
          const SizedBox(height: 4),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final r in [...kSamplePendingReasons, _kOther])
              ChoiceChip(
                label: Text(r, style: const TextStyle(fontSize: 12)),
                selected: selected == r,
                visualDensity: VisualDensity.compact,
                onSelected: (_) => _pickReason(i, r),
              ),
          ]),
          if (otherOpen) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _other[i],
              autofocus: i.reason.isEmpty,
              maxLength: 255,
              textCapitalization: TextCapitalization.sentences,
              onChanged: (v) => setState(() => i.reason = v.trim()),
              decoration: const InputDecoration(
                isDense: true,
                counterText: '',
                hintText: 'Type the reason',
              ),
            ),
          ],
        ],
      ]),
    );
  }
}
