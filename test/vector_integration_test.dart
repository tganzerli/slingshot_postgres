/// pgvector `vector` against a real server: `Param.vector` and `getVector`.
/// Needs `docker/postgres-vector/` (port 5435); skips if the native lib, the
/// server or the extension is missing.
library;

import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

const _connInfo =
    'host=localhost port=5435 dbname=teste user=postgres password=123';

void main() {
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

  for (final cacheSize in [0, 8]) {
    group('statementCacheSize $cacheSize', () {
      late PostgresConnectionPool pool;
      late PooledConnection leased;
      late PostgresQueryExecutor exec;
      var available = true;

      Future<PostgresResultSet> run(String sql,
              [List<Param> params = const [], bool binary = false]) =>
          exec.execute(sql, params: params, binaryResult: binary);

      setUpAll(() async {
        pool = PostgresConnectionPool.withBinding(
            b,
            PoolConfig(
                connInfo: _connInfo,
                minSize: 1,
                maxSize: 1,
                statementCacheSize: cacheSize,
                preservePreparedStatements: cacheSize > 0));
        try {
          await pool.start();
        } on NativePoolStartupException {
          available = false;
          return;
        }
        leased = await pool.acquire();
        exec =
            PostgresQueryExecutor(b, leased.raw, statementCache: cacheSize > 0);
        try {
          (await run('CREATE EXTENSION IF NOT EXISTS vector')).release();
        } on QueryFailedException {
          available = false;
          await leased.release();
          await pool.close();
          return;
        }
        (await run('CREATE TEMP TABLE item (id int, e vector(3), '
                'h halfvec(3), s sparsevec(5), raw bytea)'))
            .release();
        for (final (id, e) in [
          (1, [1.0, 0.0, 0.0]),
          (2, [0.0, 1.0, 0.0]),
          (3, [0.0, 0.0, 1.5]),
        ]) {
          (await run(
                  r'INSERT INTO item (id, e, h, s) VALUES ($1, $2, $3, $4)', [
            Param.int4(id),
            Param.vector(e),
            Param.halfvec(e),
            Param.sparsevec(PgSparseVector.fromMap(
                5, {for (var i = 0; i < 3; i++) i: e[i]})),
          ]))
              .release();
        }
        (await run('INSERT INTO item (id) VALUES (4)')).release();
      });

      tearDownAll(() async {
        if (!available) return;
        await leased.release();
        await pool.close();
      });

      void check(String name, Future<void> Function() body) {
        test(name, () async {
          if (!available) {
            markTestSkipped('pgvector not reachable at localhost:5435');
            return;
          }
          await body();
        });
      }

      check('reads in binary (extended protocol)', () async {
        // Twice: the second run reuses the prepared statement when cached.
        for (var i = 0; i < 2; i++) {
          final rs = await run(
              r'SELECT e FROM item WHERE id = $1', [const Param.int4(3)], true);
          expect(rs.binary, isTrue);
          expect(rs.row(0).getVector('e'), [0, 0, 1.5]);
          rs.release();
        }
      });

      check('reads in text on the extended protocol', () async {
        final rs = await run(
            r'SELECT e FROM item WHERE id = $1', [const Param.int4(3)]);
        expect(rs.binary, isFalse);
        expect(rs.row(0).getVector('e'), [0, 0, 1.5]);
        rs.release();
      });

      check('reads in text (simple protocol)', () async {
        final rs = await run('SELECT e FROM item WHERE id = 3');
        expect(rs.binary, isFalse);
        expect(rs.row(0).getVector(0), [0, 0, 1.5]);
        rs.release();
      });

      check('SQL NULL is null', () async {
        final rs = await run(
            r'SELECT e FROM item WHERE id = $1', [const Param.int4(4)]);
        expect(rs.row(0).getVector('e'), isNull);
        rs.release();
      });

      check('orders by distance with and without a cast', () async {
        for (final sql in [
          r'SELECT id FROM item WHERE e IS NOT NULL ORDER BY e <-> $1 LIMIT 1',
          r'SELECT id FROM item WHERE e IS NOT NULL '
              r'ORDER BY e <-> $1::vector LIMIT 1',
        ]) {
          final rs = await run(sql, [
            const Param.vector([0.1, 0.9, 0])
          ]);
          expect(rs.row(0).getInt('id'), 2);
          rs.release();
        }
      });

      check('built-in column types are refused', () async {
        final rs = await run(
            r'SELECT raw, id FROM item WHERE id = $1', [const Param.int4(1)]);
        expect(() => rs.row(0).getVector('raw'), throwsArgumentError);
        expect(() => rs.row(0).getVector('id'), throwsArgumentError);
        rs.release();
        expect(() => rs.row(0).getVector('raw'), throwsStateError);
      });

      check('wrong dimension fails and the connection stays usable', () async {
        await expectLater(
            run(r'INSERT INTO item (id, e) VALUES (9, $1)', [
              const Param.vector([1, 2])
            ]),
            throwsA(isA<QueryFailedException>()));
        final rs = await run('SELECT count(*) AS n FROM item');
        expect(rs.row(0).getInt('n'), 4);
        rs.release();
      });

      final sparse3 = PgSparseVector.fromMap(5, {2: 1.5});

      check('halfvec and sparsevec read in binary, text and simple', () async {
        for (final binary in [true, false]) {
          final rs = await run(r'SELECT h, s FROM item WHERE id = $1',
              [const Param.int4(3)], binary);
          expect(rs.binary, binary);
          expect(rs.row(0).getHalfVector('h'), [0, 0, 1.5]);
          expect(rs.row(0).getSparseVector('s'), sparse3);
          rs.release();
        }
        final rs = await run('SELECT h, s FROM item WHERE id = 3');
        expect(rs.row(0).getHalfVector(0), [0, 0, 1.5]);
        expect(rs.row(0).getSparseVector(1), sparse3);
        rs.release();
      });

      check('halfvec and sparsevec SQL NULL is null', () async {
        final rs = await run(r'SELECT h, s FROM item WHERE id = $1',
            [const Param.int4(4)], true);
        expect(rs.row(0).getHalfVector('h'), isNull);
        expect(rs.row(0).getSparseVector('s'), isNull);
        rs.release();
      });

      check('halfvec and sparsevec order by distance as parameters', () async {
        for (final (sql, param) in [
          (
            r'SELECT id FROM item WHERE h IS NOT NULL ORDER BY h <-> $1 LIMIT 1',
            const Param.halfvec([0.1, 0.9, 0])
          ),
          (
            r'SELECT id FROM item WHERE s IS NOT NULL '
                r'ORDER BY s <-> $1::sparsevec LIMIT 1',
            Param.sparsevec(PgSparseVector.fromMap(5, {0: 0.1, 1: 0.9}))
          ),
        ]) {
          final rs = await run(sql, [param]);
          expect(rs.row(0).getInt('id'), 2);
          rs.release();
        }
      });

      check('the server text form matches the codec', () async {
        final rs = await run(
            "SELECT '[1,2.5,-3]'::halfvec AS h, '{1:1.5,3:-2}/5'::sparsevec AS s",
            const [],
            true);
        expect(rs.row(0).getHalfVector('h'), [1, 2.5, -3]);
        expect(
            rs.row(0).getSparseVector('s'),
            PgSparseVector(5, Int32List.fromList([0, 2]),
                Float32List.fromList([1.5, -2])));
        rs.release();
      });

      check('halfvec and sparsevec accessors refuse built-in types', () async {
        final rs = await run(
            r'SELECT raw, id FROM item WHERE id = $1', [const Param.int4(1)]);
        expect(() => rs.row(0).getHalfVector('id'), throwsArgumentError);
        expect(() => rs.row(0).getSparseVector('raw'), throwsArgumentError);
        rs.release();
      });
    });
  }
}
