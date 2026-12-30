import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/utils/booking_day.dart';

void main() {
  final now = DateTime(2026, 12, 29, 22, 30); // late evening, 29 Dec

  test('only a later day is "after today" — any time today is not', () {
    expect(isAfterToday(DateTime(2026, 12, 29), now), isFalse);
    expect(isAfterToday(DateTime(2026, 12, 29, 23, 59), now), isFalse);
    expect(isAfterToday(DateTime(2026, 12, 28), now), isFalse);
    expect(isAfterToday(DateTime(2026, 12, 30), now), isTrue);
    expect(isAfterToday(DateTime(2027, 1, 2), now), isTrue);
  });

  test('day labels', () {
    expect(shortDayLabel(DateTime(2026, 12, 30), now), 'tomorrow');
    expect(shortDayLabel(DateTime(2026, 12, 31), now), '31 Dec');
    expect(shortDayLabel(DateTime(2027, 1, 2), now), '2 Jan 2027');
  });
}
