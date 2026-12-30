import 'package:flutter/material.dart';
import 'package:microlab/theme/customer_theme.dart';
import 'package:microlab/widgets/skeleton_loader.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Customer loading placeholders, shaped like the real cards and rows and built
// on SkeletonShimmer / SkeletonBox (widgets/skeleton_loader.dart).
//
// For the FIRST load of a screen or section only: a reload keeps the data on
// screen (utils/refresh_helper.dart).
//
// The shimmer paints over everything inside it, so card backgrounds and
// borders always sit outside a CxShimmer. Rows in one box share one shimmer.
// ─────────────────────────────────────────────────────────────────────────────

/// SkeletonShimmer for customer screens: still when the phone asks for reduced
/// motion, and read out as [label] (if given) instead of as empty boxes.
class CxShimmer extends StatelessWidget {
  const CxShimmer({super.key, required this.child, this.label});

  final Widget child;
  final String? label;

  @override
  Widget build(BuildContext context) => Semantics(
        label: label,
        excludeSemantics: true,
        child: MediaQuery.disableAnimationsOf(context) ? child : SkeletonShimmer(child: child),
      );
}

/// Placeholder for one line of text in [style]. It takes the exact height of
/// that line, also with a larger text size on the phone; the grey bar inside
/// is [width] wide (never wider than the space there is).
class CxSkeletonLine extends StatelessWidget {
  const CxSkeletonLine({super.key, this.width = double.infinity, this.style = CxText.body});

  final double width;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          Text(' ', style: style), // sets the height only
          SkeletonBox(
            width: width,
            height: MediaQuery.textScalerOf(context).scale(style.fontSize ?? 14) * 0.75,
            borderRadius: const BorderRadius.all(Radius.circular(4)),
          ),
        ],
      );
}

/// The white bordered card the customer lists use.
class _CardSurface extends StatelessWidget {
  const _CardSurface({required this.child, this.shadow = true});

  final Widget child;
  final bool shadow;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: CxColors.surface,
          borderRadius: CxRadius.lgAll,
          border: Border.all(color: CxColors.border),
          boxShadow: shadow
              ? const [BoxShadow(color: Color(0x0D000000), blurRadius: 10, offset: Offset(0, 2))]
              : null,
        ),
        child: child,
      );
}

/// A page of card placeholders: fills the space it gets and does not scroll.
/// Cards below the edge are not built.
class CxSkeletonCardList extends StatelessWidget {
  const CxSkeletonCardList({
    super.key,
    required this.itemBuilder,
    this.count = 6,
    this.gap = CxSpace.md,
    this.padding = const EdgeInsets.all(CxSpace.gutter),
    this.label = 'Loading',
  });

  final IndexedWidgetBuilder itemBuilder;
  final int count;
  final double gap;
  final EdgeInsets padding;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
        label: label,
        child: ListView.separated(
          physics: const NeverScrollableScrollPhysics(),
          padding: padding,
          itemCount: count,
          separatorBuilder: (_, __) => SizedBox(height: gap),
          itemBuilder: itemBuilder,
        ),
      );
}

/// Cuts a placeholder off at the bottom of the space it gets (a list area
/// inside a sheet) instead of overflowing on a short screen. Does not scroll.
class CxSkeletonViewport extends StatelessWidget {
  const CxSkeletonViewport({super.key, required this.child, this.padding = EdgeInsets.zero});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        padding: padding,
        child: child,
      );
}

// ─── Cards ───────────────────────────────────────────────────────────────────

/// My Bookings: status strip, date box, patient and tests, amount row, actions.
class CxBookingCardSkeleton extends StatelessWidget {
  const CxBookingCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _CardSurface(
        child: CxShimmer(
          child: Column(children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              child: Row(children: [
                SkeletonBox.circle(size: 16),
                SizedBox(width: 6),
                Expanded(child: CxSkeletonLine(width: 90, style: TextStyle(fontSize: 13))),
                SizedBox(width: CxSpace.sm),
                // Booking No over Ref No.
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  SizedBox(width: 110, child: CxSkeletonLine(style: CxText.caption)),
                  SizedBox(width: 80, child: CxSkeletonLine(style: CxText.caption)),
                ]),
              ]),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: Column(children: [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(
                    width: 70,
                    child: _FilledBox(
                      radius: BorderRadius.all(Radius.circular(10)),
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 10),
                        child: Column(children: [
                          Text(' ', style: TextStyle(fontSize: 12)), // time
                          SizedBox(height: 4),
                          Text(' ', style: TextStyle(fontSize: 11)), // date
                        ]),
                      ),
                    ),
                  ),
                  SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      CxSkeletonLine(width: 150, style: CxText.cardTitle),
                      SizedBox(height: 6),
                      _ChipsLine(),
                    ]),
                  ),
                ]),
                SizedBox(height: 10),
                Divider(height: 1),
                SizedBox(height: CxSpace.sm),
                Row(children: [
                  Expanded(child: CxSkeletonLine(width: 80, style: TextStyle(fontSize: 15))),
                  SkeletonBox(width: 92, height: 32, borderRadius: CxRadius.pill),
                  SizedBox(width: CxSpace.sm),
                  SizedBox(width: 48, child: CxSkeletonLine(style: TextStyle(fontSize: 13))),
                ]),
                // Reschedule / Cancel, or Rate: on every card but a cancelled one.
                SizedBox(height: CxSpace.sm),
                Row(children: [
                  Expanded(child: SkeletonBox(height: 33, borderRadius: CxRadius.pill)),
                  SizedBox(width: CxSpace.sm),
                  Expanded(child: SkeletonBox(height: 33, borderRadius: CxRadius.pill)),
                ]),
              ]),
            ),
          ]),
        ),
      );
}

/// Reports list: "Report Ready" strip, patient and date, tests, button.
class CxReportCardSkeleton extends StatelessWidget {
  const CxReportCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _CardSurface(
        child: CxShimmer(
          child: Column(children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: CxSpace.lg, vertical: 10),
              child: Row(children: [
                SkeletonBox.circle(size: 17),
                SizedBox(width: 6),
                CxSkeletonLine(width: 90, style: TextStyle(fontSize: 13)),
              ]),
            ),
            Padding(
              padding: EdgeInsets.all(CxSpace.lg),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(child: CxSkeletonLine(width: 140, style: CxText.cardTitle)),
                  SizedBox(width: 90, child: CxSkeletonLine(style: CxText.bodySecondary)),
                ]),
                SizedBox(height: 10),
                _ChipsLine(),
                SizedBox(height: 14),
                _CompactButton(),
              ]),
            ),
          ]),
        ),
      );
}

/// One report inside a booking: icon, name and date, Share / Download.
class CxReportFileSkeleton extends StatelessWidget {
  const CxReportFileSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _CardSurface(
        shadow: false,
        child: CxShimmer(
          child: Padding(
            padding: EdgeInsets.all(CxSpace.lg),
            child: Column(children: [
              Row(children: [
                SkeletonBox(width: 42, height: 42, borderRadius: CxRadius.mdAll),
                SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    CxSkeletonLine(width: 170, style: CxText.cardTitle),
                    SizedBox(height: 2),
                    CxSkeletonLine(width: 120, style: CxText.caption),
                  ]),
                ),
              ]),
              SizedBox(height: 14),
              Row(children: [
                Expanded(child: _CompactButton()),
                SizedBox(width: CxSpace.md),
                Expanded(child: _CompactButton()),
              ]),
            ]),
          ),
        ),
      );
}

/// Saved address: icon and label, address, city, and the "Set as Default"
/// row ([hasAction]; the default address has none).
class CxAddressCardSkeleton extends StatelessWidget {
  const CxAddressCardSkeleton({super.key, this.hasAction = true});

  final bool hasAction;

  @override
  Widget build(BuildContext context) => _CardSurface(
        child: CxShimmer(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const SizedBox(
                height: 30, // the edit / delete buttons' height
                child: Row(children: [
                  SkeletonBox.circle(size: 20),
                  SizedBox(width: 8),
                  Expanded(child: CxSkeletonLine(width: 70, style: TextStyle(fontSize: 15))),
                  SkeletonBox.circle(size: 18),
                  SizedBox(width: 16),
                  SkeletonBox.circle(size: 18),
                  SizedBox(width: 6),
                ]),
              ),
              const SizedBox(height: 8),
              const CxSkeletonLine(width: 260, style: CxText.bodySecondary),
              const SizedBox(height: 4),
              const CxSkeletonLine(width: 110, style: TextStyle(fontSize: 12)),
              const SizedBox(height: 10),
              if (hasAction)
                const SizedBox(
                  height: kMinInteractiveDimension,
                  child: Row(children: [
                    SizedBox(width: 10),
                    SkeletonBox(width: 110, height: 14, borderRadius: BorderRadius.all(Radius.circular(4))),
                  ]),
                ),
            ]),
          ),
        ),
      );
}

/// Family Members: photo, name, relation / gender / age chips, edit button.
class CxMemberCardSkeleton extends StatelessWidget {
  const CxMemberCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _CardSurface(
        child: CxShimmer(
          child: Padding(
            padding: EdgeInsets.fromLTRB(14, 12, 6, 12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: EdgeInsets.only(right: 12, top: 2),
                child: SkeletonBox.circle(size: 44),
              ),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  CxSkeletonLine(width: 150, style: CxText.cardTitle),
                  SizedBox(height: 6),
                  _ChipsLine(),
                ]),
              ),
              SizedBox(
                width: kMinInteractiveDimension,
                height: kMinInteractiveDimension,
                child: Center(child: SkeletonBox.circle(size: 18)),
              ),
            ]),
          ),
        ),
      );
}

// A compact CxButton: 42 px tall inside its 48 px touch area.
class _CompactButton extends StatelessWidget {
  const _CompactButton();

  @override
  Widget build(BuildContext context) => const SizedBox(
        height: kMinInteractiveDimension,
        child: Center(child: SkeletonBox(height: CxSize.buttonHeightCompact, borderRadius: CxRadius.mdAll)),
      );
}

// Two test-name chips (same height as CxChip).
class _ChipsLine extends StatelessWidget {
  const _ChipsLine();

  @override
  Widget build(BuildContext context) => const Row(children: [
        Flexible(child: _Chip(width: 96)),
        SizedBox(width: 6),
        Flexible(child: _Chip(width: 68)),
      ]);
}

class _Chip extends StatelessWidget {
  const _Chip({required this.width});
  final double width;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: width,
        child: const _FilledBox(
          radius: CxRadius.pill,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Text(' ', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          ),
        ),
      );
}

// A grey box as tall as [child] (which only sets the size).
class _FilledBox extends StatelessWidget {
  const _FilledBox({required this.radius, required this.child});
  final BorderRadius radius;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(children: [
        Positioned.fill(child: SkeletonBox(height: double.infinity, borderRadius: radius)),
        child,
      ]);
}

// ─── Rows ────────────────────────────────────────────────────────────────────

/// One list row: leading circle (or square), a title, an optional second line
/// and an optional [trailing]. No shimmer of its own: use CxSkeletonRows.
class CxSkeletonRow extends StatelessWidget {
  const CxSkeletonRow({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: CxSpace.md, vertical: 10),
    this.minHeight = 0,
    this.leading = 24,
    this.leadingRadius = CxRadius.pill,
    this.leadingGap = CxSpace.md,
    this.titleWidth = 170,
    this.titleStyle = CxText.cardTitle,
    this.subtitleWidth = 120, // 0 = no second line
    this.subtitleGap = 2,
    this.trailing,
  });

  final EdgeInsets padding;
  final double minHeight;
  final double leading;
  final BorderRadius leadingRadius;
  final double leadingGap;
  final double titleWidth;
  final TextStyle titleStyle;
  final double subtitleWidth;
  final double subtitleGap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Padding(
          padding: padding,
          child: Row(children: [
            SkeletonBox(width: leading, height: leading, borderRadius: leadingRadius),
            SizedBox(width: leadingGap),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                CxSkeletonLine(width: titleWidth, style: titleStyle),
                if (subtitleWidth > 0) ...[
                  SizedBox(height: subtitleGap),
                  CxSkeletonLine(width: subtitleWidth, style: CxText.caption),
                ],
              ]),
            ),
            if (trailing != null) ...[const SizedBox(width: CxSpace.sm), trailing!],
          ]),
        ),
      );
}

/// Rows with thin dividers and ONE shimmer for all of them. [boxed] draws the
/// white bordered box around them.
class CxSkeletonRows extends StatelessWidget {
  const CxSkeletonRows({
    super.key,
    required this.rowBuilder,
    this.count = 3,
    this.boxed = true,
    this.label = 'Loading',
  });

  final Widget Function(int index) rowBuilder;
  final int count;
  final bool boxed;
  final String label;

  @override
  Widget build(BuildContext context) {
    final rows = CxShimmer(
      label: label,
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) const Divider(height: 1),
          rowBuilder(i),
        ],
      ]),
    );
    return boxed ? _CardSurface(child: rows) : rows;
  }
}

/// How a test row looks where the list is shown.
enum CxTestRowStyle {
  /// The test catalogue: one bordered box, 24 px checkbox.
  catalogue,

  /// The "Add tests" sheets: smaller rows, no box around them.
  sheet,
}

/// Tests loading: the catalogue and the "Add tests" sheets.
class CxTestListSkeleton extends StatelessWidget {
  const CxTestListSkeleton({super.key, this.style = CxTestRowStyle.catalogue, this.count = 8});

  final CxTestRowStyle style;
  final int count;

  static const _widths = <double>[190, 140, 220, 160]; // uneven, like names

  @override
  Widget build(BuildContext context) {
    final sheet = style == CxTestRowStyle.sheet;
    return CxSkeletonRows(
      label: 'Loading tests',
      count: count,
      boxed: !sheet,
      rowBuilder: (i) => CxSkeletonRow(
        padding: sheet
            ? const EdgeInsets.fromLTRB(0, 4, 4, 4)
            : const EdgeInsets.fromLTRB(CxSpace.md, 10, CxSpace.lg, 10),
        minHeight: sheet ? 44 : 0,
        leading: sheet ? 22 : 24,
        leadingGap: sheet ? 10 : CxSpace.md,
        titleWidth: _widths[i % _widths.length],
        titleStyle: sheet
            ? const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.3)
            : CxText.cardTitle,
        subtitleWidth: 130,
        subtitleGap: sheet ? 0 : 3,
        trailing: const SizedBox(width: 44, child: CxSkeletonLine(style: CxText.price)),
      ),
    );
  }
}

/// Edit booking: each test in its own card.
class CxTestCardSkeleton extends StatelessWidget {
  const CxTestCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _CardSurface(
        shadow: false,
        child: CxShimmer(
          child: CxSkeletonRow(
            padding: EdgeInsets.all(CxSpace.md),
            leading: 22,
            leadingGap: 10,
            trailing: SizedBox(width: 44, child: CxSkeletonLine(style: TextStyle(fontSize: 15))),
          ),
        ),
      );
}

/// Test details: the tests or groups inside a package.
class CxTestDetailsSkeleton extends StatelessWidget {
  const CxTestDetailsSkeleton({super.key, this.count = 5});

  final int count;

  static const _widths = <double>[180, 130, 210, 150];

  @override
  Widget build(BuildContext context) => CxSkeletonRows(
        label: 'Loading test details',
        count: count,
        boxed: false,
        rowBuilder: (i) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: CxSkeletonLine(width: _widths[i % _widths.length], style: CxText.cardTitle),
        ),
      );
}

// ─── Time slots ──────────────────────────────────────────────────────────────

/// Time slots: equal boxes, [columns] in a row. The defaults are checkout's.
class CxSlotGridSkeleton extends StatelessWidget {
  const CxSlotGridSkeleton({
    super.key,
    this.count = 9,
    this.columns = 3,
    this.spacing = 6,
    this.minHeight = 0,
    this.verticalPadding = 8,
    this.fontSize = 12,
  });

  final int count;
  final int columns;
  final double spacing;
  final double minHeight;
  final double verticalPadding;
  final double fontSize;

  @override
  Widget build(BuildContext context) => CxShimmer(
        label: 'Finding available slots',
        child: LayoutBuilder(builder: (context, box) {
          final width = (box.maxWidth - spacing * (columns - 1)) / columns;
          return Wrap(
            spacing: spacing,
            runSpacing: spacing,
            children: List.generate(
              count,
              (_) => SizedBox(
                width: width,
                child: _FilledBox(
                  radius: CxRadius.mdAll,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: minHeight),
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: verticalPadding),
                      child: Text(' ', style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              ),
            ),
          );
        }),
      );
}
