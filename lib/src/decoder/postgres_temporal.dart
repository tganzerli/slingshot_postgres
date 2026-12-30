/// Wire codecs of `time` and `interval`.
library;

import 'dart:typed_data';

import 'postgres_interval.dart';

/// Text `time`: `HH:MM:SS[.ffffff]`, up to `24:00:00`.
final RegExp _time = RegExp(r'^(\d\d):(\d\d):(\d\d)(?:\.(\d{1,6}))?$');

/// Text `interval` with `IntervalStyle = postgres` (the server default).
final RegExp _postgresStyle = RegExp(r'^(?:([+-]?\d+) years? ?)?'
    r'(?:([+-]?\d+) mons? ?)?'
    r'(?:([+-]?\d+) days? ?)?'
    r'(?:([+-])?(\d+):(\d\d):(\d\d)(?:\.(\d{1,6}))?)?$');

/// Text `interval` with `IntervalStyle = iso_8601`.
final RegExp _isoStyle = RegExp(r'^P(?:(-?\d+)Y)?(?:(-?\d+)M)?(?:(-?\d+)D)?'
    r'(?:T(?:(-?\d+)H)?(?:(-?\d+)M)?(?:(-)?(\d+)(?:\.(\d{1,6}))?S)?)?$');

int _int(String? digits) => digits == null ? 0 : int.parse(digits);

int _micros(int hours, int minutes, int seconds, String? fraction) =>
    hours * Duration.microsecondsPerHour +
    minutes * Duration.microsecondsPerMinute +
    seconds * Duration.microsecondsPerSecond +
    (fraction == null ? 0 : int.parse(fraction.padRight(6, '0')));

Duration timeFromText(String s) {
  final m = _time.firstMatch(s);
  if (m == null) throw FormatException('not a time value', s);
  return Duration(
      microseconds: _micros(_int(m[1]), _int(m[2]), _int(m[3]), m[4]));
}

/// Binary `time`: `int64` microseconds since midnight.
Duration timeFromBinary(Uint8List bytes) {
  if (bytes.length != 8) {
    throw FormatException('time must be 8 bytes, got ${bytes.length}');
  }
  return Duration(microseconds: ByteData.sublistView(bytes).getInt64(0));
}

PostgresInterval intervalFromText(String s) {
  if (s == 'infinity' || s == '-infinity') throw _infinite();
  final pg = s.isEmpty ? null : _postgresStyle.firstMatch(s);
  if (pg != null) {
    final time = _micros(_int(pg[5]), _int(pg[6]), _int(pg[7]), pg[8]);
    return PostgresInterval(
      months: _int(pg[1]) * 12 + _int(pg[2]),
      days: _int(pg[3]),
      microseconds: pg[4] == '-' ? -time : time,
    );
  }
  final iso = _isoStyle.firstMatch(s);
  if (iso != null) {
    final seconds = _micros(0, 0, _int(iso[7]), iso[8]);
    return PostgresInterval(
      months: _int(iso[1]) * 12 + _int(iso[2]),
      days: _int(iso[3]),
      microseconds: _micros(_int(iso[4]), _int(iso[5]), 0, null) +
          (iso[6] == '-' ? -seconds : seconds),
    );
  }
  throw FormatException(
      'interval text is not in the postgres or iso_8601 IntervalStyle; '
      'set one of them or read the column with binaryResult: true',
      s);
}

/// Binary `interval`: `int64` microseconds, `int32` days, `int32` months.
PostgresInterval intervalFromBinary(Uint8List bytes) {
  if (bytes.length != 16) {
    throw FormatException('interval must be 16 bytes, got ${bytes.length}');
  }
  final data = ByteData.sublistView(bytes);
  final micros = data.getInt64(0);
  final days = data.getInt32(8);
  final months = data.getInt32(12);
  // PostgreSQL 17 `infinity` / `-infinity`: all three at their limit.
  if ((micros == 0x7FFFFFFFFFFFFFFF &&
          days == 0x7FFFFFFF &&
          months == 0x7FFFFFFF) ||
      (micros == -0x8000000000000000 &&
          days == -0x80000000 &&
          months == -0x80000000)) {
    throw _infinite();
  }
  return PostgresInterval(months: months, days: days, microseconds: micros);
}

FormatException _infinite() => const FormatException(
    'interval is infinity/-infinity, which has no PostgresInterval value');
