// Appointment-day helpers for the technician app (dates as on this phone).

/// Whether [d] (an appointment date) is after today.
bool isAfterToday(DateTime d, [DateTime? now]) {
  final n = now ?? DateTime.now();
  return DateTime(d.year, d.month, d.day).isAfter(DateTime(n.year, n.month, n.day));
}

/// "tomorrow" / "30 Dec" / "2 Jan 2027" — for messages about a later day.
String shortDayLabel(DateTime d, [DateTime? now]) {
  final n = now ?? DateTime.now();
  final days = DateTime(d.year, d.month, d.day).difference(DateTime(n.year, n.month, n.day)).inDays;
  if (days == 1) return 'tomorrow';
  const months = ['', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return d.year == n.year ? '${d.day} ${months[d.month]}' : '${d.day} ${months[d.month]} ${d.year}';
}
