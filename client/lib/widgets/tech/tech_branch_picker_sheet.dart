import 'package:flutter/material.dart';
import 'package:microlab/models.dart';
import 'package:microlab/theme/tech_theme.dart';
import 'package:microlab/widgets/tech/tech_sheet.dart';

/// Bottom sheet to pick a branch/lab: the title and search box stay at the
/// top and only the list scrolls. Shows every branch (search by name, city or
/// pincode); [homeBranchId] comes first, then A–Z. Returns the picked branch,
/// or null when closed.
Future<BranchModel?> showTechBranchPicker({
  required BuildContext context,
  required List<BranchModel> branches,
  String? selectedId,
  String? homeBranchId,
  String title = 'Select branch/lab',
}) {
  return showModalBottomSheet<BranchModel>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    constraints: const BoxConstraints(maxWidth: TechSize.sheetMaxWidth),
    builder: (_) => TechThemeScope(
      child: TechSheetFrame(
        title: title,
        scrollable: false,
        padding: const EdgeInsets.fromLTRB(TechSpace.gutter, 0, TechSpace.gutter, TechSpace.md),
        child: _BranchPicker(
          branches: branches,
          selectedId: selectedId,
          homeBranchId: homeBranchId,
        ),
      ),
    ),
  );
}

class _BranchPicker extends StatefulWidget {
  final List<BranchModel> branches;
  final String? selectedId;
  final String? homeBranchId;
  const _BranchPicker({required this.branches, this.selectedId, this.homeBranchId});

  @override
  State<_BranchPicker> createState() => _BranchPickerState();
}

class _BranchPickerState extends State<_BranchPicker> {
  final _searchCtrl = TextEditingController();
  String _query = '';
  late final List<BranchModel> _sorted;

  @override
  void initState() {
    super.initState();
    _sorted = [...widget.branches]..sort((a, b) {
        final ah = a.id == widget.homeBranchId, bh = b.id == widget.homeBranchId;
        if (ah != bh) return ah ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _place(BranchModel b) => [b.location, b.pincode]
      .map((v) => (v ?? '').trim())
      .where((v) => v.isNotEmpty)
      .join(' - ');

  @override
  Widget build(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final shown = q.isEmpty
        ? _sorted
        : _sorted.where((b) => '${b.name} ${_place(b)}'.toLowerCase().contains(q)).toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // No autofocus: the keyboard only opens when the technician taps here,
        // so the list keeps the screen until they want to search.
        TextField(
          controller: _searchCtrl,
          onChanged: (v) => setState(() => _query = v),
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: 'Search branch, city or pincode',
            prefixIcon: const Icon(Icons.search_rounded, size: 20, color: TechColors.textHint),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear',
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => setState(() { _searchCtrl.clear(); _query = ''; }),
                  ),
          ),
        ),
        const SizedBox(height: TechSpace.sm),
        Padding(
          padding: const EdgeInsets.only(bottom: 4, left: 2),
          child: Text(
            q.isEmpty ? '${shown.length} branches' : '${shown.length} of ${_sorted.length} branches',
            style: TechText.caption,
          ),
        ),
        Flexible(
          child: shown.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: TechSpace.xl),
                  child: Text('No branch matches your search',
                      textAlign: TextAlign.center, style: TechText.bodySecondary),
                )
              : Scrollbar(
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    itemCount: shown.length,
                    separatorBuilder: (_, __) => const Divider(height: 1, color: TechColors.border),
                    itemBuilder: (_, i) {
                      final b = shown[i];
                      final sel = b.id == widget.selectedId;
                      final home = b.id == widget.homeBranchId;
                      final place = _place(b);
                      return InkWell(
                        onTap: () => Navigator.pop(context, b),
                        child: Container(
                          color: sel ? TechColors.brandSurface : null,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                          child: Row(children: [
                            Icon(Icons.location_city_outlined, size: 20,
                                color: sel ? TechColors.brand : TechColors.textHint),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(b.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: sel ? FontWeight.w700 : FontWeight.w600,
                                      color: TechColors.textPrimary,
                                    )),
                                if (place.isNotEmpty || home)
                                  Text(
                                    [if (home) 'Your branch', if (place.isNotEmpty) place].join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TechText.caption,
                                  ),
                              ]),
                            ),
                            if (sel) const Icon(Icons.check_circle_rounded, size: 20, color: TechColors.brand),
                          ]),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}
