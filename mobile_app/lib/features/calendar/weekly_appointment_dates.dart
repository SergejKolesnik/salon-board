import 'package:intl/intl.dart';

/// A bounded weekly series scheduled by civil date, not elapsed hours.
/// UTC date arithmetic deliberately avoids daylight-saving changes: the
/// visit retains the original local start time supplied separately.
class WeeklyAppointmentDates {
  WeeklyAppointmentDates(DateTime first, int count)
      : items = List.unmodifiable(_build(first, count));

  static const maxCount = 26;
  final List<DateTime> items;

  List<String> get isoDates =>
      items.map(DateFormat('yyyy-MM-dd').format).toList();

  static List<DateTime> _build(DateTime first, int count) {
    if (count < 2 || count > maxCount) {
      throw RangeError.range(count, 2, maxCount, 'count');
    }
    return List.generate(
      count,
      (index) => DateTime.utc(first.year, first.month, first.day + 7 * index),
    );
  }
}

class WeeklyAppointmentConflict implements Exception {
  WeeklyAppointmentConflict(List<String> dates)
      : dates = List.unmodifiable(dates);

  final List<String> dates;
}
