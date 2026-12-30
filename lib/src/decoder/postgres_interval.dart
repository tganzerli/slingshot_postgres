/// Value of a Postgres `interval` column.
///
/// Public surface of the package — exported from
/// `slingshot_postgres.dart`.
library;

/// A Postgres `interval`: months, days and microseconds, kept apart as the
/// server keeps them.
///
/// A [Duration] cannot hold one: a month has no fixed length, and a day is
/// not always 24 hours once a time zone is applied. Each field carries its
/// own sign (`1 mon -2 days` is `months: 1, days: -2`).
///
/// Equality is on the three fields: `1 day` and `24:00:00` are different
/// values here.
final class PostgresInterval {
  /// Whole months; a year counts as 12.
  final int months;

  /// Whole days.
  final int days;

  /// The time part, in microseconds.
  final int microseconds;

  const PostgresInterval({
    this.months = 0,
    this.days = 0,
    this.microseconds = 0,
  });

  @override
  bool operator ==(Object other) =>
      other is PostgresInterval &&
      other.months == months &&
      other.days == days &&
      other.microseconds == microseconds;

  @override
  int get hashCode => Object.hash(months, days, microseconds);

  /// ISO 8601 form, as the server writes it with `IntervalStyle = iso_8601`
  /// (`P1Y2M3DT4H5M6.7S`; zero is `PT0S`). The server reads it back.
  @override
  String toString() {
    final out = StringBuffer('P');
    final years = months ~/ 12;
    final rest = months.remainder(12);
    if (years != 0) out.write('${years}Y');
    if (rest != 0) out.write('${rest}M');
    if (days != 0) out.write('${days}D');
    if (microseconds != 0 || out.length == 1) {
      out.write('T');
      final hours = microseconds ~/ Duration.microsecondsPerHour;
      final minutes = microseconds.remainder(Duration.microsecondsPerHour) ~/
          Duration.microsecondsPerMinute;
      final micros = microseconds.remainder(Duration.microsecondsPerMinute);
      if (hours != 0) out.write('${hours}H');
      if (minutes != 0) out.write('${minutes}M');
      if (micros != 0 || (hours == 0 && minutes == 0)) {
        final fraction = micros
            .remainder(Duration.microsecondsPerSecond)
            .abs()
            .toString()
            .padLeft(6, '0')
            .replaceFirst(RegExp(r'0+$'), '');
        if (micros < 0) out.write('-');
        out.write((micros ~/ Duration.microsecondsPerSecond).abs());
        if (fraction.isNotEmpty) out.write('.$fraction');
        out.write('S');
      }
    }
    return out.toString();
  }

  /// [toString], so that `jsonEncode` accepts a row holding an interval.
  String toJson() => toString();
}
