/// Arrays, `time`, `interval` and `enum` in results. The codec tests need no
/// database; the round trips need the dev Postgres and skip without it.
library;

import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/decoder/postgres_decoder.dart';
import 'package:slingshot_postgres/src/decoder/postgres_type.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

Object? _text(String s, int oid) => decodeByOid(_bytes(s), oid);

Uint8List _int32s(List<int> values) {
  final data = ByteData(4 * values.length);
  for (var i = 0; i < values.length; i++) {
    data.setInt32(4 * i, values[i]);
  }
  return data.buffer.asUint8List();
}

String? _noNativeLib() {
  try {
    loadNativeDb();
    return null;
  } on StateError {
    return 'native library not available';
  }
}

void main() {
  group('codec', () {
    test('text array literals', () {
      expect(_text('{1,NULL,-3}', PostgresOid.int4Array), [1, null, -3]);
      expect(_text('{1,NULL}', PostgresOid.int4Array), isA<List<int?>>());
      expect(
          _text(r'{a,"b,c","d\"e\\f","NULL",NULL,""}', PostgresOid.textArray),
          ['a', 'b,c', r'd"e\f', 'NULL', null, '']);
      expect(_text('{}', PostgresOid.int8Array), isA<List<int?>>());
      expect(_text('{{1,2},{3,NULL}}', PostgresOid.int4Array), [
        [1, 2],
        [3, null]
      ]);
      expect(_text('[0:1]={7,8}', PostgresOid.int2Array), [7, 8]);
      expect(_text('{null,"{}"}', PostgresOid.jsonArray), [
        null,
        <String, Object?>{},
      ]);
    });

    test('malformed text arrays throw FormatException', () {
      for (final bad in [
        '',
        '1,2',
        '{',
        '{1',
        '{1,',
        '{1,}',
        '{"a',
        r'{"a\',
        '{1}x',
        '{1}{2}',
        '[0:1]{1}',
        '{{{{{{{1}}}}}}}',
      ]) {
        expect(() => _text(bad, PostgresOid.textArray), throwsFormatException,
            reason: bad);
      }
    });

    test('malformed binary arrays throw FormatException', () {
      const int4 = PostgresOid.int4;
      final good = _int32s([1, 0, int4, 1, 1, 4, 5]);
      expect(decodeByOidBinary(good, PostgresOid.int4Array), [5]);
      for (final bad in [
        Uint8List(0),
        Uint8List.sublistView(good, 0, 24), // element cut
        _int32s([1, 0, int4]), // no dimension header
        _int32s([9, 0, int4]), // too many dimensions
        _int32s([1, 0, int4, 1 << 30, 1]), // length past the payload
        _int32s([1, 0, int4, 1, 1, -2]), // negative element length
        _int32s([1, 0, int4, 1, 1, 4, 5, 6]), // trailing bytes
        _int32s([1, 0, PostgresOid.text, 1, 1, 4, 5]), // other element type
      ]) {
        expect(() => decodeByOidBinary(bad, PostgresOid.int4Array),
            throwsFormatException,
            reason: '$bad');
      }
    });

    test('time', () {
      expect(_text('00:00:00', PostgresOid.time), Duration.zero);
      expect(_text('04:05:06.7', PostgresOid.time),
          const Duration(hours: 4, minutes: 5, seconds: 6, milliseconds: 700));
      expect(_text('24:00:00', PostgresOid.time), const Duration(days: 1));
      expect(() => _text('noon', PostgresOid.time), throwsFormatException);
      expect(() => decodeByOidBinary(Uint8List(4), PostgresOid.time),
          throwsFormatException);
    });

    test('interval text in the two supported styles', () {
      const full =
          PostgresInterval(months: 14, days: 3, microseconds: 14706789000);
      expect(_text('1 year 2 mons 3 days 04:05:06.789', PostgresOid.interval),
          full);
      expect(_text('P1Y2M3DT4H5M6.789S', PostgresOid.interval), full);
      expect(_text('-1 mons +2 days -00:00:00.5', PostgresOid.interval),
          const PostgresInterval(months: -1, days: 2, microseconds: -500000));
      expect(_text('PT-0.5S', PostgresOid.interval),
          const PostgresInterval(microseconds: -500000));
      expect(_text('00:00:00', PostgresOid.interval), const PostgresInterval());
      expect(_text('PT0S', PostgresOid.interval), const PostgresInterval());
      expect(_text('2562047788:00:54.775807', PostgresOid.interval),
          const PostgresInterval(microseconds: 9223372036854775807));
    });

    test('interval: infinity and other styles throw FormatException', () {
      for (final bad in [
        'infinity',
        '-infinity',
        '',
        '@ 1 year 2 mons ago', // postgres_verbose
        '+1-2 +3 +4:05:06', // sql_standard
        '1-2',
        '3 4:05:06',
      ]) {
        expect(() => _text(bad, PostgresOid.interval), throwsFormatException,
            reason: bad);
      }
      final infinite = ByteData(16)
        ..setInt64(0, 9223372036854775807)
        ..setInt32(8, 0x7FFFFFFF)
        ..setInt32(12, 0x7FFFFFFF);
      expect(
          () => decodeByOidBinary(
              infinite.buffer.asUint8List(), PostgresOid.interval),
          throwsFormatException);
      expect(() => decodeByOidBinary(Uint8List(8), PostgresOid.interval),
          throwsFormatException);
    });

    test('PostgresInterval prints ISO 8601 and encodes to JSON', () {
      const value =
          PostgresInterval(months: -14, days: 3, microseconds: -3600000001);
      expect('$value', 'P-1Y-2M3DT-1H-0.000001S');
      expect(_text('$value', PostgresOid.interval), value);
      expect(jsonEncode([const PostgresInterval()]), '["PT0S"]');
    });

    test('type tags', () {
      expect(postgresTypeFromOid(PostgresOid.time), PostgresType.time);
      expect(postgresTypeFromOid(PostgresOid.interval), PostgresType.interval);
      expect(postgresTypeFromOid(PostgresOid.textArray), PostgresType.array);
      expect(postgresTypeFromOid(PostgresOid.numericArray), PostgresType.array);
      expect(postgresTypeFromOid(1266), PostgresType.unknown); // timetz
    });
  });

  group('against the dev Postgres', skip: _noNativeLib(), () {
    late PostgresConnectionPool pool;

    setUpAll(() async {
      pool = PostgresConnectionPool(
          PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
      await pool.start();
      await withPostgresConnection(pool, (exec) async {
        for (final sql in [
          'DROP TYPE IF EXISTS rt_mood CASCADE',
          "CREATE TYPE rt_mood AS ENUM ('sad', 'ok, fine', 'NULL', 'feliz é')",
        ]) {
          (await exec.execute(sql)).release();
        }
      });
    });

    tearDownAll(() async {
      await withPostgresConnection(pool, (exec) async {
        (await exec.execute('DROP TYPE IF EXISTS rt_mood CASCADE')).release();
      });
      await pool.close();
    });

    Future<void> query(
        String sql, bool binary, void Function(PostgresResultRow) check) {
      return withPostgresConnection(pool, (exec) async {
        final rs = await exec.execute(sql, binaryResult: binary);
        try {
          check(rs.row(0));
        } finally {
          rs.release();
        }
      });
    }

    for (final binary in [false, true]) {
      final format = binary ? 'binary' : 'text';

      test('arrays of every built-in element type, $format', () async {
        await query('''
SELECT ARRAY[true,false,NULL] AS b, ARRAY[1,2]::int2[] AS i2,
  array_agg(g ORDER BY g) AS i4, ARRAY[9223372036854775807] AS i8,
  ARRAY[1.5,'NaN']::float4[] AS f4, ARRAY[-2.25]::float8[] AS f8,
  ARRAY[12345678901234567890.50]::numeric[] AS n,
  ARRAY['a','b,c','d"e\\f','NULL',NULL,'',' x ','é{}'] AS t,
  ARRAY['v']::varchar[] AS v, ARRAY['ab']::char(3)[] AS bp,
  ARRAY['pg_class']::name[] AS nm, ARRAY['r']::"char"[] AS c,
  ARRAY['\\x00ff'::bytea] AS by, ARRAY[DATE '2026-12-28'] AS d,
  ARRAY[TIME '04:05:06.000007'] AS tm,
  ARRAY[TIMESTAMP '2026-12-28 10:00:00'] AS ts,
  ARRAY[TIMESTAMPTZ '2026-12-28 10:00:00+00'] AS tz,
  ARRAY[INTERVAL '1 mon -2 days'] AS iv,
  ARRAY['00000000-0000-0000-0000-0000000000ab'::uuid] AS u,
  ARRAY['{"a":1}'::json, 'null'] AS j, ARRAY['[1,"x"]'::jsonb, 'null'] AS jb,
  ARRAY[[1,2],[3,4]] AS m, '{}'::int4[] AS e, NULL::int4[] AS nothing,
  '\\x0102'::bytea AS bytes
FROM generate_series(1,3) g''', binary, (row) {
          expect(row['b'], [true, false, null]);
          expect(row['i2'], [1, 2]);
          expect(row.getList<int>('i4'), [1, 2, 3]);
          expect(row['i8'], [9223372036854775807]);
          final f4 = row.getList<double>('f4')!;
          expect(f4.first, 1.5);
          expect(f4.last!.isNaN, isTrue);
          expect(row['f8'], [-2.25]);
          expect('${row.getList<PostgresNumeric>('n')!.single}',
              '12345678901234567890.50');
          expect(
              row['t'], ['a', 'b,c', r'd"e\f', 'NULL', null, '', ' x ', 'é{}']);
          expect(row['v'], ['v']);
          expect(row['bp'], ['ab ']);
          expect(row['nm'], ['pg_class']);
          expect(row['c'], ['r']);
          expect(row.getList<Uint8List>('by')!.single, [0, 255]);
          expect(row['d'], [DateTime(2026, 12, 28)]);
          expect(row['tm'], [
            const Duration(hours: 4, minutes: 5, seconds: 6, microseconds: 7)
          ]);
          expect(row['ts'], [DateTime(2026, 12, 28, 10)]);
          expect(row['tz'], [DateTime.utc(2026, 12, 28, 10)]);
          expect(row['iv'], [const PostgresInterval(months: 1, days: -2)]);
          expect(row['u'], ['00000000-0000-0000-0000-0000000000ab']);
          expect(row['j'], [
            {'a': 1},
            null
          ]);
          expect(row['jb'], [
            [1, 'x'],
            null
          ]);
          expect(row['m'], [
            [1, 2],
            [3, 4]
          ]);
          expect((row['m'] as List).first, isA<List<int?>>());
          expect(row['e'], isA<List<int?>>());
          expect(row['e'], isEmpty);
          expect(row['nothing'], isNull);
          expect(row.getList<int>('nothing'), isNull);
          expect(() => row.getList<int>('bytes'), throwsArgumentError);
        });
      });

      test(
          'JSON null is read as null, unlike SQL NULL only on the server, '
          '$format', () async {
        for (final type in ['json', 'jsonb']) {
          await query(
              "SELECT v, v IS NULL AS sql_null, s, s IS NULL AS s_sql_null, "
              "ARRAY[v, s] AS a FROM (SELECT ' null '::$type AS v, "
              'NULL::$type AS s) q',
              binary, (row) {
            expect(row['v'], isNull);
            expect(row.getJson('v'), isNull);
            expect(row.toMap(), {
              'v': null,
              'sql_null': false,
              's': null,
              's_sql_null': true,
              'a': [null, null],
            });
          });
        }
      });

      test('time and interval, $format', () async {
        await query(
            "SELECT TIME '23:59:59.999999' AS t, "
            "INTERVAL '1 year 2 mons 3 days 04:05:06.789' AS i, "
            "INTERVAL '-1 year -2 mons +3 days -04:05:06' AS n, "
            "INTERVAL '0' AS z, INTERVAL '1000 hours' AS h",
            binary, (row) {
          expect(
              row.getDuration('t'), const Duration(days: 1, microseconds: -1));
          expect(
              row.getInterval('i'),
              const PostgresInterval(
                  months: 14, days: 3, microseconds: 14706789000));
          expect(
              row.getInterval('n'),
              const PostgresInterval(
                  months: -14, days: 3, microseconds: -14706000000));
          expect(row.getInterval('z'), const PostgresInterval());
          expect(row.getInterval('h'),
              const PostgresInterval(microseconds: 3600000000000));
        });
      });

      test('enum and enum arrays, $format', () async {
        await query(
            "SELECT 'feliz é'::rt_mood AS m, NULL::rt_mood AS n, "
            'enum_range(NULL::rt_mood) AS all_of_them, '
            "ARRAY[NULL,'NULL']::rt_mood[] AS nulls, "
            "'{}'::rt_mood[] AS empty, "
            "ARRAY[['sad'],['sad']]::rt_mood[] AS deep, "
            "1 AS builtin, ARRAY['a'] AS texts",
            binary, (row) {
          expect(row.getEnum('m'), 'feliz é');
          expect(row.getEnum('n'), isNull);
          expect(row.getEnumList('all_of_them'),
              ['sad', 'ok, fine', 'NULL', 'feliz é']);
          expect(row.getEnumList('nulls'), [null, 'NULL']);
          expect(row.getEnumList('empty'), isEmpty);
          expect(row['m'], isA<Uint8List>());
          expect(() => row.getEnumList('m'), throwsFormatException);
          expect(() => row.getEnumList('deep'), throwsFormatException);
          expect(() => row.getEnum('builtin'), throwsArgumentError);
          expect(() => row.getEnumList('texts'), throwsArgumentError);
        });
      });
    }

    test('interval in iso_8601 and sql_standard IntervalStyle', () async {
      await withPostgresConnection(pool, (exec) async {
        Future<Object?> read(String style) async {
          (await exec.execute('SET IntervalStyle = $style')).release();
          final rs = await exec
              .execute("SELECT INTERVAL '-1 year -2 mons +3 days -04:05:06'");
          try {
            return rs.row(0)[0];
          } finally {
            rs.release();
          }
        }

        expect(
            await read('iso_8601'),
            const PostgresInterval(
                months: -14, days: 3, microseconds: -14706000000));
        await expectLater(read('sql_standard'), throwsFormatException);
        await expectLater(read('postgres_verbose'), throwsFormatException);
        (await exec.execute('RESET IntervalStyle')).release();
      });
    });
  });
}
