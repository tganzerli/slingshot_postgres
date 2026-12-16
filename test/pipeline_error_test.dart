/// A failing statement in a pipeline throws, and the worker rolls back only a
/// transaction the pipeline itself opened. Requires the dev Postgres.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'pipeline_error';

String _insert(int id) => 'INSERT INTO $_table VALUES ($id)';
const _boom = 'SELECT 1/0';

Future<void> _sql(PostgresQueryExecutorContract e, String s) async =>
    (await e.execute(s)).release();

Future<void> _pipe(PostgresQueryExecutorContract e, List<String> q) =>
    (e as PostgresQueryExecutor).executePipeline(q);

Matcher _failed(String sql, String message) =>
    throwsA(isA<QueryFailedException>()
        .having((e) => e.sql, 'sql', sql)
        .having((e) => '$e', 'message', contains(message)));

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  final configs = <String, PoolConfig>{
    'default reset': PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    'deferred reset': PoolConfig(
        connInfo: _connInfo, minSize: 1, maxSize: 1, deferSessionReset: true),
    'no reset': PoolConfig(
        connInfo: _connInfo, minSize: 1, maxSize: 1, sessionResetQuery: null),
  };

  for (final MapEntry(key: mode, value: config) in configs.entries) {
    group(mode, () {
      late PostgresConnectionPool pool;
      var skip = binding == null;

      setUp(() async {
        if (skip) return;
        pool = PostgresConnectionPool.withBinding(binding!, config);
        try {
          await pool.start();
        } on NativePoolStartupException {
          skip = true;
          return;
        }
        await withPostgresConnection(pool, (e) async {
          await _sql(e, 'DROP TABLE IF EXISTS $_table');
          await _sql(e,
              'CREATE TABLE $_table (id int UNIQUE DEFERRABLE INITIALLY DEFERRED)');
        });
      });
      tearDown(() async {
        if (!skip) await pool.close();
      });

      void check(String name, Future<void> Function() body) {
        test(name, () async {
          if (skip) {
            markTestSkipped('Postgres not reachable');
            return;
          }
          await body();
        });
      }

      // Reads through a fresh lease, which also proves it came back clean.
      Future<String?> ids() => withPostgresConnection(pool, (e) async {
            final rs = await e.execute(
                "SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') "
                'AS v FROM $_table');
            try {
              return rs.row(0).getString('v');
            } finally {
              rs.release();
            }
          });

      check('in a unit of work: throws and keeps the transaction', () async {
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await _sql(uow.executor, _insert(1));
        await expectLater(_pipe(uow.executor, [_insert(2), _boom, _insert(3)]),
            _failed(_boom, 'division by zero'));
        await expectLater(_sql(uow.executor, _insert(4)),
            throwsA(isA<QueryFailedException>()));
        await uow.rollback();
        await uow.close();
        expect(await ids(), '');
      });

      check('released with the transaction aborted', () async {
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await expectLater(
            _pipe(uow.executor, [_boom]), _failed(_boom, 'division by zero'));
        await uow.close();
        await withPostgresConnection(pool, (e) => _sql(e, _insert(5)));
        expect(await ids(), '5');
      });

      check('withPipelinedTransaction throws on the failing statement',
          () async {
        await expectLater(
            withPipelinedTransaction(pool, [_insert(1), _boom, _insert(2)]),
            _failed(_boom, 'division by zero'));
        expect(await ids(), '');
      });

      check('withPipelinedTransaction throws on a failing COMMIT', () async {
        await expectLater(
            withPipelinedTransaction(pool, [_insert(1), _insert(1)]),
            _failed('COMMIT', 'duplicate key'));
        expect(await ids(), '');
      });

      check('autocommit: throws, connection stays usable, error not repeated',
          () async {
        await withPostgresConnection(pool, (e) async {
          await expectLater(
              _pipe(e, [_boom]), _failed(_boom, 'division by zero'));
          await _pipe(e, [_insert(1)]);
          await _sql(e, _insert(2));
        });
        expect(await ids(), '1,2');
      });

      check('autocommit: an error raised at the Sync', () async {
        await withPostgresConnection(pool, (e) async {
          await expectLater(_pipe(e, [_insert(1), _insert(1)]),
              throwsA(isA<QueryFailedException>()));
          await _pipe(e, [_insert(2)]);
        });
        expect(await ids(), '2');
      });

      for (final copy in [
        'COPY (SELECT 1) TO STDOUT',
        'COPY $_table FROM STDIN'
      ]) {
        check('$copy drops the session instead of spinning', () async {
          final uow = PostgresUnitOfWork(pool);
          await uow.begin();
          await _sql(uow.executor, _insert(1));
          await expectLater(
              _pipe(uow.executor, [copy]).timeout(const Duration(seconds: 10)),
              throwsA(isA<ConnectionLostException>()));
          await expectLater(_sql(uow.executor, _insert(2)),
              throwsA(isA<ConnectionLostException>()));
          await uow.close();
          expect(await ids(), '');
        });
      }

      check('timeout inside a transaction writes nothing afterwards', () async {
        final leased = await pool.acquire();
        final exec = PostgresQueryExecutor(binding!, leased.raw,
            timeout: const Duration(milliseconds: 100));
        await _sql(exec, 'BEGIN');
        await expectLater(_pipe(exec, ['SELECT pg_sleep(2)']),
            throwsA(isA<QueryTimeoutException>()));
        await expectLater(
            _sql(exec, _insert(1)), throwsA(isA<QueryFailedException>()));
        await _sql(exec, 'ROLLBACK');
        await leased.release();
        expect(await ids(), '');
      });
    });
  }
}
