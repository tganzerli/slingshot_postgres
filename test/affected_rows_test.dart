/// `PostgresResultSet.affectedRows` on every execution path. Requires the dev
/// Postgres.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'affected_rows';
const _bump = 'UPDATE $_table SET v = v + 1';
const _bumpFrom = 'UPDATE $_table SET v = v + 1 WHERE id >= \$1';

int? _take(PostgresResultSet rs) {
  final n = rs.affectedRows;
  rs.release();
  return n;
}

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  test('an empty result set has no count', () {
    expect(PostgresResultSet.empty().affectedRows, isNull);
  });

  final configs = <String, PoolConfig>{
    'default reset': PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    'statement cache': PoolConfig(
      connInfo: _connInfo,
      minSize: 1,
      maxSize: 1,
      statementCacheSize: 16,
      preservePreparedStatements: true,
    ),
  };

  for (final MapEntry(key: mode, value: config) in configs.entries) {
    group(mode, () {
      late PostgresConnectionPool pool;
      var skip = binding == null;

      setUpAll(() async {
        if (skip) return;
        pool = PostgresConnectionPool.withBinding(binding!, config);
        try {
          await pool.start();
        } on NativePoolStartupException {
          skip = true;
        }
      });

      setUp(() async {
        if (skip) return;
        await withPostgresConnection(pool, (e) async {
          (await e.execute('DROP TABLE IF EXISTS $_table')).release();
          (await e.execute('CREATE TABLE $_table (id int PRIMARY KEY, v int)'))
              .release();
          (await e.execute(
            'INSERT INTO $_table SELECT g, 0 FROM generate_series(1, 12) g',
          ))
              .release();
        });
      });

      tearDownAll(() async {
        if (skip) return;
        await withPostgresConnection(
          pool,
          (e) async =>
              (await e.execute('DROP TABLE IF EXISTS $_table')).release(),
        );
        await pool.close();
      });

      void dbTest(String name, Future<void> Function() body) {
        test(name, () async {
          if (skip) return markTestSkipped('no Postgres or native library');
          await body();
        });
      }

      Future<void> onConnection(
        Future<void> Function(PostgresQueryExecutor e) body,
      ) =>
          withPostgresConnection(pool, (e) => body(e as PostgresQueryExecutor));

      dbTest('simple UPDATE, DELETE and INSERT, more than one digit', () async {
        await onConnection((e) async {
          final update = await e.execute(_bump);
          expect(update.rowCount, 0);
          expect(update.affectedRows, 12);
          update.release();
          expect(update.affectedRows, 12, reason: 'readable after release');
          expect(_take(await e.execute('DELETE FROM $_table WHERE id > 9')), 3);
          expect(
            _take(await e.execute('INSERT INTO $_table VALUES (20, 0)')),
            1,
          );
        });
      });

      dbTest('parameterised, matching and matching nothing', () async {
        await onConnection((e) async {
          Future<int?> from(int id) async =>
              _take(await e.execute(_bumpFrom, params: [Param.int4(id)]));
          expect(await from(3), 10);
          expect(await from(3), 10, reason: 'again, from the statement cache');
          expect(await from(100), 0);
        });
      });

      dbTest('RETURNING and SELECT give the number of rows', () async {
        await onConnection((e) async {
          expect(_take(await e.execute('$_bump RETURNING id')), 12);
          expect(_take(await e.execute('SELECT * FROM $_table')), 12);
        });
      });

      dbTest('no count for BEGIN, CREATE TABLE and SHOW', () async {
        await onConnection((e) async {
          expect(_take(await e.execute('BEGIN')), isNull);
          expect(_take(await e.execute('COMMIT')), isNull);
          expect(
            _take(await e.execute('CREATE TEMP TABLE t_ar (a int)')),
            isNull,
          );
          expect(_take(await e.execute('SHOW server_version')), isNull);
        });
      });

      dbTest('several statements in one string give the first count', () async {
        await onConnection((e) async {
          expect(
            _take(
              await e.execute('$_bump WHERE id <= 2; $_bump WHERE id <= 5'),
            ),
            2,
          );
        });
      });

      dbTest('first statement of a transaction (deferred BEGIN)', () async {
        await withTransaction(pool, (e) async {
          expect(_take(await e.execute(_bump)), 12);
        });
        await withTransaction(pool, (e) async {
          expect(
            _take(await e.execute(_bumpFrom, params: [Param.int4(2)])),
            11,
          );
        });
      });

      dbTest('batch and multi-read', () async {
        await onConnection((e) async {
          final sets = await e.executeBatch([
            PgBatchQuery(_bumpFrom, [Param.int4(1)]),
            PgBatchQuery(_bumpFrom, [Param.int4(12)]),
          ]);
          expect(sets.map(_take), [12, 1]);
          final reads = await e.executeMultiRead([
            'SELECT 1',
            'SELECT id FROM $_table',
          ]);
          expect(reads.map(_take), [1, 12]);
        });
      });

      dbTest('commitWith and commitWithLeading', () async {
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        expect(
          _take(await uow.commitWith(PgBatchQuery(_bumpFrom, [Param.int4(1)]))),
          12,
        );
        await uow.begin();
        expect(
          _take(
            await uow.commitWithLeading([
              PgBatchQuery(_bumpFrom, [Param.int4(1)]),
            ], PgBatchQuery(_bumpFrom, [Param.int4(11)])),
          ),
          2,
        );
      });
    });
  }
}
