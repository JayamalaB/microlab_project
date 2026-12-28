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

/// A prescription shown above the tests in the checklist. A test/package
/// prescription ([required]) must be ticked Verified before Confirm; a doctor
/// prescription is only ticked Reviewed and never blocks.
class SampleChecklistPrescription {
  final String id;          // the caller's key, e.g. 'doc:47' or 'req:12'
  final String patientName;
  final String label;       // e.g. 'Doctor prescription', 'Test prescription · 24 Dec'
  final List<String> imageUrls;
  final bool required;
  bool checked;             // verified (required) / reviewed (optional)

  SampleChecklistPrescription({
    required this.id,
    required this.patientName,
    required this.label,
    required this.imageUrls,
    required this.required,
    this.checked = false,
  });

  SampleChecklistPrescription copy() => SampleChecklistPrescription(
      id: id, patientName: patientName, label: label, imageUrls: imageUrls,
      required: required, checked: checked);
}

/// Reasons offered for a test left pending; "Other" asks for the technician's
/// own words.
const kSamplePendingReasons = ['Patient refused', 'Sample not collected'];
const _kOther = 'Other';

/// Opens the Sample Collected checklist: every test on the visit, each marked
/// Collected or Pending; a pending one needs a reason. Confirm is enabled only
/// when every test is settled and every required prescription is verified.
/// Returns the final state of every item (only on Confirm), or null when
/// closed. On Confirm the [prescriptions] passed in are updated in place
/// with what was ticked. With [onPrescriptionCheck], a tick is saved at once
/// (and stays, locked, even if the sheet is closed); it returns false when the
/// save failed, and the tick is undone.
Future<List<SampleChecklistItem>?> showSampleChecklistSheet({
  required BuildContext context,
  required List<SampleChecklistGroup> groups,
  List<SampleChecklistPrescription> prescriptions = const [],
  Future<bool> Function(SampleChecklistPrescription rx)? onPrescriptionCheck,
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
        subtitle: prescriptions.isEmpty
            ? 'Mark each test. A test not collected needs a reason.'
            : 'Verify each prescription, then mark each test. A test not collected needs a reason.',
        scrollable: false,
        padding: const EdgeInsets.fromLTRB(TechSpace.gutter, 0, TechSpace.gutter, TechSpace.md),
        child: _SampleChecklist(groups: groups, prescriptions: prescriptions, onPrescriptionCheck: onPrescriptionCheck),
      ),
    ),
  );
}

class _SampleChecklist extends StatefulWidget {
  final List<SampleChecklistGroup> groups;
  final List<SampleChecklistPrescription> prescriptions;
  final Future<bool> Function(SampleChecklistPrescription rx)? onPrescriptionCheck;
  const _SampleChecklist({required this.groups, this.prescriptions = const [], this.onPrescriptionCheck});

  @override
  State<_SampleChecklist> createState() => _SampleChecklistState();
}

class _SampleChecklistState extends State<_SampleChecklist> {
  // Working copies — nothing changes outside until Confirm.
  late final List<SampleChecklistGroup> _groups = [
    for (final g in widget.groups)
      SampleChecklistGroup(patientName: g.patientName, items: [for (final i in g.items) i.copy()]),
  ];
  late final List<SampleChecklistPrescription> _rx = [for (final r in widget.prescriptions) r.copy()];
  // Items whose "Other" reason box is open, with its text controller.
  final Map<SampleChecklistItem, TextEditingController> _other = {};
  // Prescriptions whose tick is being saved.
  final Set<SampleChecklistPrescription> _rxSaving = {};

  Future<void> _tickRx(int k, bool v) async {
    final r = _rx[k];
    final save = widget.onPrescriptionCheck;
    if (save == null) {
      setState(() => r.checked = v);
      return;
    }
    if (!v || r.checked || _rxSaving.contains(r)) return; // a saved tick can't be undone
    setState(() => _rxSaving.add(r));
    final ok = await save(widget.prescriptions[k]);
    if (!mounted) return;
    setState(() {
      _rxSaving.remove(r);
      if (ok) {
        r.checked = true;
        widget.prescriptions[k].checked = true;
      }
    });
  }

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
    final rxOpen = _rx.where((r) => r.required && !r.checked).length;
    final canConfirm = total > 0 && open == 0 && rxOpen == 0;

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
                if (_rx.isNotEmpty) ...[
                  _sectionLabel('Prescriptions'),
                  for (var k = 0; k < _rx.length; k++) _rxRow(k),
                  _sectionLabel('Tests'),
                ],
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
              rxOpen > 0
                  ? 'Verify ${rxOpen == 1 ? 'the prescription' : 'all $rxOpen prescriptions'} before collecting the sample.'
                  : '$open ${open == 1 ? 'test needs' : 'tests need'} to be marked collected, or a reason it wasn\'t.',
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
              onPressed: canConfirm
                  ? () {
                      for (var k = 0; k < _rx.length; k++) {
                        widget.prescriptions[k].checked = _rx[k].checked;
                      }
                      Navigator.pop(context, _all.toList());
                    }
                  : null,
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

  Widget _sectionLabel(String t) => Padding(
        padding: const EdgeInsets.only(top: TechSpace.xs, bottom: 6),
        child: Text(t.toUpperCase(),
            style: TechText.caption.copyWith(fontWeight: FontWeight.w800, letterSpacing: 0.6)),
      );

  Widget _rxRow(int k) {
    final r = _rx[k];
    final saving = _rxSaving.contains(r);
    final locked = widget.onPrescriptionCheck != null && r.checked;
    final tone = r.checked ? TechColors.brand : (r.required ? TechColors.warning : TechColors.border);
    return Container(
      margin: const EdgeInsets.only(bottom: TechSpace.sm),
      decoration: BoxDecoration(
        color: r.checked ? TechColors.brandSurface : Colors.white,
        borderRadius: TechRadius.mdAll,
        border: Border.all(color: tone),
      ),
      padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
      child: Row(children: [
        if (r.imageUrls.isNotEmpty)
          GestureDetector(
            onTap: () => _viewImages(r),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(r.imageUrls.first, width: 48, height: 48, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox(
                      width: 48, height: 48, child: Icon(Icons.description_outlined, color: TechColors.textSecondary))),
            ),
          ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(r.patientName,
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: TechColors.textPrimary)),
            Text(
              r.imageUrls.length > 1 ? '${r.label} · ${r.imageUrls.length} images' : r.label,
              style: TechText.caption,
            ),
            if (!r.required)
              Text('Optional — does not block', style: TechText.caption.copyWith(fontStyle: FontStyle.italic)),
          ]),
        ),
        if (saving)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 18),
            child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else
          FilterChip(
            label: Text(r.required ? 'Verified' : 'Reviewed', style: const TextStyle(fontSize: 12)),
            selected: r.checked,
            visualDensity: VisualDensity.compact,
            onSelected: locked ? null : (v) => _tickRx(k, v),
          ),
      ]),
    );
  }

  void _viewImages(SampleChecklistPrescription r) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: Text('${r.patientName} · ${r.label}', style: const TextStyle(fontSize: 15)),
        ),
        body: PageView(children: [
          for (final u in r.imageUrls)
            InteractiveViewer(
              child: Center(child: Image.network(u, fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => const Icon(Icons.broken_image, color: Colors.white54, size: 48))),
            ),
        ]),
      ),
    ));
  }
}
