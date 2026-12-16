/// `bit` and `varbit`: decoded as a `String` of `0` and `1` in text and
/// binary results, sent with `Param.bit` / `Param.varbit`. The codec tests
/// need no database; the round trips need the dev Postgres and skip
/// without it.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/decoder/postgres_bit.dart';
import 'package:slingshot_postgres/src/decoder/postgres_decoder.dart';
import 'package:slingshot_postgres/src/decoder/postgres_type.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'bit_types_roundtrip';

void main() {
  group('codec', () {
    test('Param.bit / Param.varbit are binary with the built-in OIDs', () {
      const b = Param.bit('10101');
      expect(b.oid, PostgresOid.bit);
      expect(b.format, 1);
      expect(b.encode(), [0, 0, 0, 5, 0xA8]);
      const v = Param.varbit('');
      expect(v.oid, PostgresOid.varbit);
      expect(v.encode(), [0, 0, 0, 0]);
    });

    test('binary round trip across byte boundaries', () {
      for (final bits in ['', '1', '0', '10101', '11111111', '100000001']) {
        expect(bitStringFromBinary(encodeBitStringBinary(bits, 'bits')), bits);
      }
    });

    test('encode rejects characters other than 0 and 1', () {
      for (final bad in ['012', 'a', '1 0', '١']) {
        expect(() => Param.bit(bad).encode(), throwsArgumentError, reason: bad);
        expect(() => Param.varbit(bad).encode(), throwsArgumentError,
            reason: bad);
      }
    });

    test('binary decode rejects a length that does not match', () {
      for (final bad in <List<int>>[
        [],
        [0, 0, 0, 9, 0xFF], // 9 bits need 2 bytes
        [0, 0, 0, 1, 0x80, 0], // 1 bit in 2 bytes
        [0xFF, 0xFF, 0xFF, 0xFF], // negative count
      ]) {
        expect(() => bitStringFromBinary(Uint8List.fromList(bad)),
            throwsArgumentError,
            reason: '$bad');
      }
    });

    test('decoder dispatch: both OIDs, both formats, as String', () {
      for (final oid in [PostgresOid.bit, PostgresOid.varbit]) {
        expect(decodeByOid(Uint8List.fromList('0101'.codeUnits), oid), '0101');
        expect(decodeByOidBinary(Uint8List.fromList([0, 0, 0, 4, 0x50]), oid),
            '0101');
        expect(postgresTypeFromOid(oid), PostgresType.text);
      }
    });
  });

  group('against the dev Postgres', () {
    PostgresBinding? binding;
    try {
      binding = PostgresBinding(loadNativeDb());
      binding.initDartApi(ffi.NativeApi.initializeApiDLData);
    } on StateError {
      binding = null;
    }
    if (binding == null) {
      test('skipped (native library not built)', () {
        markTestSkipped('libnative_db not available');
      });
      return;
    }
    final b = binding;
    PostgresConnectionPool? pool;

    setUpAll(() async {
      final p = PostgresConnectionPool.withBinding(
          b, PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
      try {
        await p.start();
      } on NativePoolStartupException {
        return;
      }
      pool = p;
      await _run(b, p, 'DROP TABLE IF EXISTS $_table');
      await _run(b, p,
          'CREATE TABLE $_table (id int PRIMARY KEY, f bit(8), v varbit)');
    });

    tearDownAll(() async {
      final p = pool;
      if (p == null) return;
      await _run(b, p, 'DROP TABLE IF EXISTS $_table');
      await p.close();
    });

    final rows = <int, (String?, String?)>{
      1: ('10101010', '10101'),
      2: ('00000001', ''),
      3: (null, null),
      4: ('11111111', '1' * 1000),
    };

    for (final binary in [false, true]) {
      test('round trip, ${binary ? 'binary' : 'text'} results', () async {
        final p = pool;
        if (p == null) return markTestSkipped('Postgres not reachable');
        final leased = await p.acquire();
        try {
          final exec = PostgresQueryExecutor(b, leased.raw);
          (await exec.execute('DELETE FROM $_table')).release();
          for (final e in rows.entries) {
            final (f, v) = e.value;
            (await exec.execute(
              'INSERT INTO $_table VALUES (\$1, \$2, \$3)',
              params: [
                Param.int4(e.key),
                f == null
                    ? const Param.nullValue(PostgresOid.bit)
                    : Param.bit(f),
                v == null
                    ? const Param.nullValue(PostgresOid.varbit)
                    : Param.varbit(v),
              ],
            ))
                .release();
          }
          final rs = await exec.execute(
              'SELECT id, f, v FROM $_table ORDER BY id',
              binaryResult: binary);
          try {
            final got = {
              for (final r in rs.rows)
                r.getInt('id')!: (r['f'] as String?, r['v'] as String?)
            };
            expect(got, rows);
            expect(rs.rows.first.toMap()['f'], '10101010');
          } finally {
            rs.release();
          }
        } finally {
          await leased.release();
        }
      });
    }

    test('bit(8) with another length is the server error', () async {
      final p = pool;
      if (p == null) return markTestSkipped('Postgres not reachable');
      final leased = await p.acquire();
      try {
        final exec = PostgresQueryExecutor(b, leased.raw);
        await expectLater(
          exec.execute('INSERT INTO $_table VALUES (99, \$1, NULL)',
              params: [const Param.bit('101')]),
          throwsA(isA<QueryFailedException>()),
        );
      } finally {
        await leased.release();
      }
    });
  });
}

Future<void> _run(
    PostgresBinding b, PostgresConnectionPool p, String sql) async {
  final leased = await p.acquire();
  try {
    (await PostgresQueryExecutor(b, leased.raw).execute(sql)).release();
  } finally {
    await leased.release();
  }
}
