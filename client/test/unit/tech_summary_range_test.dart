import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/widgets/tech/tech_summary_cards.dart';

// Same cases as the server's _summaryRange test (technician.profile.test.js).
void main() {
  final now = DateTime(2026, 11, 18, 10); // Wed 18 Nov 2026
  DateTimeRange r(DateTime a, DateTime b) => DateTimeRange(start: a, end: b);

  test('periods', () {
    expect(TechSummaryCards.rangeOf('all', now), isNull);
    expect(TechSummaryCards.rangeOf('today', now), r(DateTime(2026, 11, 18), DateTime(2026, 11, 18)));
    expect(TechSummaryCards.rangeOf('tomorrow', now), r(DateTime(2026, 11, 19), DateTime(2026, 11, 19)));
    expect(TechSummaryCards.rangeOf('yesterday', now), r(DateTime(2026, 11, 17), DateTime(2026, 11, 17)));
    expect(TechSummaryCards.rangeOf('this_week', now), r(DateTime(2026, 11, 16), DateTime(2026, 11, 18)));
    expect(TechSummaryCards.rangeOf('last_week', now), r(DateTime(2026, 11, 9), DateTime(2026, 11, 15)));
    expect(TechSummaryCards.rangeOf('this_month', now), r(DateTime(2026, 11, 1), DateTime(2026, 11, 18)));
    expect(TechSummaryCards.rangeOf('last_month', now), r(DateTime(2026, 10, 1), DateTime(2026, 10, 31)));
  });

  test('month and year edges', () {
    expect(TechSummaryCards.rangeOf('tomorrow', DateTime(2026, 12, 31, 9)),
        r(DateTime(2027, 1, 1), DateTime(2027, 1, 1)));
    expect(TechSummaryCards.rangeOf('yesterday', DateTime(2027, 1, 1, 9)),
        r(DateTime(2026, 12, 31), DateTime(2026, 12, 31)));
    expect(TechSummaryCards.rangeOf('last_month', DateTime(2027, 1, 10)),
        r(DateTime(2026, 12, 1), DateTime(2026, 12, 31)));
  });
}
