import 'package:flutter/material.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/theme/tech_theme.dart';
import 'package:microlab/widgets/skeleton_loader.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Technician loading placeholders, shaped like the real cards and rows and
// built on SkeletonShimmer / SkeletonBox (widgets/skeleton_loader.dart).
//
// For the FIRST load of a screen or section only: a reload keeps the data on
// screen (utils/refresh_helper.dart).
//
// The shimmer paints over everything inside it, so card backgrounds and
// borders always sit outside a TechShimmer.
// ─────────────────────────────────────────────────────────────────────────────

/// SkeletonShimmer for technician screens: still when the phone asks for
/// reduced motion, and read out as [label] (if given) instead of as boxes.
class TechShimmer extends StatelessWidget {
  const TechShimmer({super.key, required this.child, this.label});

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
class TechSkeletonLine extends StatelessWidget {
  const TechSkeletonLine({super.key, this.width = double.infinity, this.style = TechText.body});

  final double width;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          Text(' ', style: style), // sets the height only
          SkeletonBox(
            width: width,
            height: MediaQuery.textScalerOf(context).scale(style.fontSize ?? 13) * 0.75,
            borderRadius: const BorderRadius.all(Radius.circular(4)),
          ),
        ],
      );
}

/// [count] rows under each other, with a divider between them.
class _Rows extends StatelessWidget {
  const _Rows({required this.count, required this.row, this.dividerColor});

  final int count;
  final Widget row;
  final Color? dividerColor;

  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) Divider(height: 1, color: dividerColor),
          row,
        ],
      ]);
}

class _Bordered extends StatelessWidget {
  const _Bordered({required this.child, this.padding = EdgeInsets.zero});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: TechRadius.mdAll,
          border: Border.all(color: TechColors.border),
        ),
        padding: padding,
        child: child,
      );
}

// ─── Home and History ────────────────────────────────────────────────────────

/// Home / History booking card: time box, name and lines, action buttons.
class TechJobCardSkeleton extends StatelessWidget {
  const TechJobCardSkeleton({super.key, this.actions = 2});

  /// Home has two buttons (Manage, Start), History one (View).
  final int actions;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: TechSpace.md),
        child: Material(
          color: TechColors.brandSurface,
          shape: const RoundedRectangleBorder(
            borderRadius: TechRadius.lgAll,
            side: BorderSide(color: AppColors.brandGreenLight),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: TechShimmer(
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const _TimeBox(),
                const SizedBox(width: 10),
                const Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    // The name, beside the round call button.
                    SizedBox(
                      height: 32,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: TechSkeletonLine(width: 110, style: TechText.cardTitle),
                      ),
                    ),
                    SizedBox(height: 2),
                    TechSkeletonLine(width: 130, style: TextStyle(fontSize: 11.5)),
                    SizedBox(height: 4),
                    TechSkeletonLine(width: 150, style: TextStyle(fontSize: 11.5)),
                    SizedBox(height: 6),
                    _Pill(),
                  ]),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: actions == 1 ? 72 : 84,
                  child: Column(children: [
                    for (var i = 0; i < actions; i++) ...[
                      if (i > 0) const SizedBox(height: 6),
                      const SkeletonBox(height: TechSize.minTouch, borderRadius: TechRadius.mdAll),
                    ],
                  ]),
                ),
              ]),
            ),
          ),
        ),
      );
}

class _TimeBox extends StatelessWidget {
  const _TimeBox();

  @override
  Widget build(BuildContext context) => Container(
        width: 76,
        padding: const EdgeInsets.all(8),
        decoration: const BoxDecoration(
          color: Color(0xFFE0E0DD),
          borderRadius: BorderRadius.all(Radius.circular(10)),
        ),
        // Text only for the height: time, part of the day, date.
        child: const Column(children: [
          Text(' ', style: TextStyle(fontSize: 12.5)),
          SizedBox(height: 2),
          Text(' ', style: TextStyle(fontSize: 10)),
          SizedBox(height: 4),
          Text(' ', style: TextStyle(fontSize: 10.5)),
        ]),
      );
}

class _Pill extends StatelessWidget {
  const _Pill();

  @override
  Widget build(BuildContext context) => Container(
        width: 84,
        padding: const EdgeInsets.symmetric(vertical: 4), // 3 + the border
        decoration: const BoxDecoration(
          color: Color(0xFFE0E0DD),
          borderRadius: BorderRadius.all(Radius.circular(6)),
        ),
        child: const Text(' ', style: TextStyle(fontSize: 10.5)),
      );
}

/// A page of [TechJobCardSkeleton]s: fills the space it gets, does not scroll.
class TechJobListSkeleton extends StatelessWidget {
  const TechJobListSkeleton({super.key, required this.label, this.actions = 2});

  final String label;
  final int actions;

  @override
  Widget build(BuildContext context) => Semantics(
        label: label,
        child: ListView.builder(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.all(TechSpace.lg),
          itemCount: 5,
          itemBuilder: (_, __) => TechJobCardSkeleton(actions: actions),
        ),
      );
}

/// Summary: the four number cards and the all-time line.
class TechSummarySkeleton extends StatelessWidget {
  const TechSummarySkeleton({super.key});

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Loading summary',
        child: Column(children: [
          Row(children: [
            for (var i = 0; i < 4; i++) ...[
              if (i > 0) const SizedBox(width: 6),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: TechRadius.lgAll,
                    border: Border.all(color: TechColors.border),
                  ),
                  child: const TechShimmer(
                    child: Column(children: [
                      SizedBox(width: 34, child: TechSkeletonLine(style: TextStyle(fontSize: 17))),
                      SizedBox(height: 2),
                      SizedBox(width: 52, child: TechSkeletonLine(style: TechText.caption)),
                    ]),
                  ),
                ),
              ),
            ],
          ]),
          const SizedBox(height: 8),
          const TechShimmer(child: TechSkeletonLine(width: 150, style: TextStyle(fontSize: 12))),
        ]),
      );
}

// ─── Profile ─────────────────────────────────────────────────────────────────

/// My Branches: closed branch tiles.
class TechBranchListSkeleton extends StatelessWidget {
  const TechBranchListSkeleton({super.key});

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Loading your branches',
        child: Column(children: [
          for (var i = 0; i < 2; i++)
            const Padding(
              padding: EdgeInsets.only(bottom: TechSpace.sm),
              child: _Bordered(
                padding: EdgeInsets.fromLTRB(14, 7, 8, 7),
                child: SizedBox(
                  height: 36,
                  child: TechShimmer(
                    child: Row(children: [
                      SkeletonBox.circle(size: 18),
                      SizedBox(width: 10),
                      Expanded(child: TechSkeletonLine(width: 140, style: TechText.cardTitle)),
                      SkeletonBox.circle(size: 20),
                      SizedBox(width: 6),
                    ]),
                  ),
                ),
              ),
            ),
        ]),
      );
}

// ─── Manage Booking ──────────────────────────────────────────────────────────

/// Tests of a booking: icon, name, price, ✕. [bordered] as on the main list.
class TechTestRowsSkeleton extends StatelessWidget {
  const TechTestRowsSkeleton({super.key, this.count = 2, this.bordered = true});

  final int count;
  final bool bordered;

  static const _row = Padding(
    padding: EdgeInsets.symmetric(vertical: 2),
    child: SizedBox(
      height: 40,
      child: Row(children: [
        SizedBox(width: 36, child: Center(child: SkeletonBox.circle(size: 18))),
        SizedBox(width: 4),
        Expanded(child: TechSkeletonLine(width: 150)),
        SizedBox(width: 8),
        SizedBox(width: 36, child: TechSkeletonLine()),
        SizedBox(width: 40),
      ]),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final rows = TechShimmer(
      label: 'Loading tests',
      child: _Rows(count: count, row: _row, dividerColor: bordered ? TechColors.border : Colors.transparent),
    );
    return bordered ? _Bordered(padding: const EdgeInsets.only(left: 4), child: rows) : rows;
  }
}

/// Billing Summary: tests, service charge, total and the amount due box.
class TechBillSkeleton extends StatelessWidget {
  const TechBillSkeleton({super.key});

  static Widget _line(double label, [TextStyle style = const TextStyle(fontSize: 13)]) => Row(children: [
        Expanded(child: TechSkeletonLine(width: label, style: style)),
        SizedBox(width: 48, child: TechSkeletonLine(style: style)),
      ]);

  @override
  Widget build(BuildContext context) => TechShimmer(
        label: 'Loading bill',
        child: Column(children: [
          _line(140),
          const SizedBox(height: 4),
          _line(100),
          const Divider(height: 24),
          _line(80, const TextStyle(fontSize: 14)),
          const SizedBox(height: TechSpace.md),
          const SkeletonBox(height: 42, borderRadius: TechRadius.mdAll),
        ]),
      );
}

/// Family Members: one member with a test.
class TechMemberSkeleton extends StatelessWidget {
  const TechMemberSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const _Bordered(
        padding: EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: TechShimmer(
          label: 'Loading family members',
          child: Row(children: [
            SkeletonBox.circle(size: 32),
            SizedBox(width: 10),
            Expanded(child: TechSkeletonLine(width: 150)),
            SkeletonBox(width: 70, height: 22, borderRadius: BorderRadius.all(Radius.circular(999))),
          ]),
        ),
      );
}

/// Prescription card: the notice, a patient's name and the document box.
class TechDocsSkeleton extends StatelessWidget {
  const TechDocsSkeleton({super.key});

  @override
  Widget build(BuildContext context) => const TechShimmer(
        label: 'Loading prescriptions',
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SkeletonBox(height: 60, borderRadius: TechRadius.mdAll),
          SizedBox(height: TechSpace.lg),
          TechSkeletonLine(width: 120, style: TechText.cardTitle),
          SizedBox(height: TechSpace.sm),
          SkeletonBox(width: 90, height: 90, borderRadius: TechRadius.mdAll),
        ]),
      );
}

/// Rows of a test picker: tick, name and details, price. Cut off at the end
/// of the space it gets.
class TechPickerSkeleton extends StatelessWidget {
  const TechPickerSkeleton({super.key, this.padding = EdgeInsets.zero});

  final EdgeInsets padding;

  static const _row = Padding(
    padding: EdgeInsets.fromLTRB(12, 8, 12, 8),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(padding: EdgeInsets.only(top: 2), child: SkeletonBox.circle(size: 22)),
      SizedBox(width: 10),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TechSkeletonLine(width: 170, style: TextStyle(fontSize: 13, height: 1.3)),
          SizedBox(height: 2),
          TechSkeletonLine(width: 110, style: TextStyle(fontSize: 11)),
        ]),
      ),
      SizedBox(width: 8),
      SizedBox(width: 40, child: TechSkeletonLine()),
    ]),
  );

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        padding: padding,
        child: const TechShimmer(label: 'Loading tests', child: _Rows(count: 10, row: _row)),
      );
}

/// Add member: the family list to choose from.
class TechFamilyListSkeleton extends StatelessWidget {
  const TechFamilyListSkeleton({super.key});

  static const _row = Padding(
    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    child: Row(children: [
      SkeletonBox.circle(size: 34),
      SizedBox(width: 10),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TechSkeletonLine(width: 130, style: TechText.cardTitle),
          SizedBox(height: 2),
          TechSkeletonLine(width: 90, style: TextStyle(fontSize: 14)),
        ]),
      ),
      SkeletonBox.circle(size: 22),
    ]),
  );

  @override
  Widget build(BuildContext context) => const SingleChildScrollView(
        physics: NeverScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(TechSpace.gutter, TechSpace.md, TechSpace.gutter, TechSpace.sm),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TechShimmer(child: TechSkeletonLine(width: 150, style: TechText.bodySecondary)),
          SizedBox(height: TechSpace.sm),
          _Bordered(
            child: TechShimmer(
              label: 'Loading family members',
              child: _Rows(count: 4, row: _row, dividerColor: TechColors.border),
            ),
          ),
        ]),
      );
}
