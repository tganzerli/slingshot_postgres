/// A deferred BEGIN or session reset that never reached the server stays
/// pending. Requires the dev Postgres; skips otherwise.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:slingshot_postgres/src/postgres/session_reset.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'lost_begin';
const _bad = Param.int2(99999); // throws while encoding
const _insert = 'INSERT INTO $_table VALUES (1)';

Future<void> _sql(PostgresQueryExecutorContract e, String s,
        [List<Param> params = const []]) async =>
    (await e.execute(s, params: params)).release();

Future<String?> _one(PostgresQueryExecutorContract e, String s) async {
  final rs = await e.execute(s);
  try {
    return rs.row(0).getString('v');
  } finally {
    rs.release();
  }
}

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  late PostgresConnectionPool pool;
  var skip = binding == null;

  Future<void> start(PoolConfig config) async {
    if (skip) return;
    pool = PostgresConnectionPool.withBinding(binding!, config);
    try {
      await pool.start();
    } on NativePoolStartupException {
      skip = true;
    }
  }

  void check(String name, Future<void> Function() body) {
    test(name, () async {
      if (skip) {
        markTestSkipped('Postgres not reachable');
        return;
      }
      await body();
    });
  }

  Future<String?> rows() => withPostgresConnection(
      pool, (e) => _one(e, 'SELECT count(*)::text AS v FROM $_table'));

  group('deferred BEGIN', () {
    setUp(() async {
      await start(PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
      if (skip) return;
      await withPostgresConnection(pool, (e) async {
        await _sql(e, 'DROP TABLE IF EXISTS $_table');
        await _sql(e, 'CREATE TABLE $_table (id int)');
      });
    });
    tearDown(() async {
      if (!skip) await pool.close();
    });

    // Each way of making the first dispatch fail before it is sent.
    final failures =
        <String, Future<void> Function(PostgresQueryExecutorContract)>{
      'execute': (e) => _sql(e, r'SELECT $1', [_bad]),
      'batch': (e) => (e as PostgresBatchExecutor).executeBatch([
            const PgBatchQuery(r'SELECT $1', [Param.int4(1)]),
            const PgBatchQuery(r'SELECT $1', [_bad]),
          ]),
    };

    for (final MapEntry(key: name, value: fail) in failures.entries) {
      check('$name: rollback undoes what came after', () async {
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await expectLater(fail(uow.executor), throwsArgumentError);
        await _sql(uow.executor, _insert);
        await uow.rollback();
        await uow.close();
        expect(await rows(), '0');
      });

      check('$name: commit writes once', () async {
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await expectLater(fail(uow.executor), throwsArgumentError);
        await _sql(uow.executor, _insert);
        await uow.commit();
        await uow.close();
        expect(await rows(), '1');
      });
    }

    check('libpq refuses to send (too many parameters)', () async {
      final uow = PostgresUnitOfWork(pool);
      await uow.begin();
      await expectLater(
          _sql(uow.executor, 'SELECT 1',
              List.filled(70000, const Param.int4(1))),
          throwsA(isA<QueryFailedException>()));
      try {
        await _sql(uow.executor, _insert);
      } on QueryFailedException {
        // An aborted transaction is as good: nothing gets written.
      }
      await uow.rollback();
      await uow.close();
      expect(await rows(), '0');
    });

    check('timeout on the first statement', () async {
      final leased = await pool.acquire();
      final exec = PostgresQueryExecutor(binding!, leased.raw,
          deferredBegin: true, timeout: const Duration(milliseconds: 100));
      await expectLater(
          _sql(exec, r'SELECT pg_sleep($1)', [const Param.float8(2)]),
          throwsA(isA<QueryTimeoutException>()));
      // Inside an aborted transaction this fails; in autocommit it writes.
      try {
        await _sql(exec, _insert);
      } on QueryFailedException {
        // Expected when the transaction stayed open.
      }
      await _sql(exec, 'ROLLBACK');
      await leased.release();
      expect(await rows(), '0');
    });

    // Each path that can have its request refused: the slot is taken by
    // another executor on the same connection.
    final refused = <String, Future<Object?> Function(PostgresQueryExecutor)>{
      'extended': (e) => _sql(e, r'SELECT $1', [const Param.int4(1)]),
      'simple': (e) => _sql(e, 'SELECT 1'),
      'batch': (e) => e.executeBatch(const [PgBatchQuery('SELECT 1')]),
      'multi-read': (e) => e.executeMultiRead(['SELECT 1']),
      'standalone BEGIN': (e) {
        PostgresQueryExecutor.debugForceStandaloneBegin = true;
        return _sql(e, r'SELECT $1', [const Param.int4(1)]);
      },
      'empty batch': (e) => e.executeBatch(const []),
      'empty multi-read': (e) => e.executeMultiRead(const []),
      'pipeline': (e) => e.executePipeline(['SELECT 1']),
    };

    for (final MapEntry(key: name, value: send) in refused.entries) {
      check('refused submit: $name', () async {
        final leased = await pool.acquire();
        final busy = PostgresQueryExecutor(binding!, leased.raw);
        final exec =
            PostgresQueryExecutor(binding, leased.raw, deferredBegin: true);
        final running = _sql(busy, 'SELECT pg_sleep(0.3)');
        try {
          await expectLater(send(exec), throwsA(isA<QueryFailedException>()));
        } finally {
          PostgresQueryExecutor.debugForceStandaloneBegin = false;
        }
        await running;
        await _sql(exec, _insert);
        await _sql(exec, 'ROLLBACK');
        await leased.release();
        expect(await rows(), '0');
      });
    }
  });

  for (final preserve in [false, true]) {
    group('deferred reset, preservePreparedStatements $preserve', () {
      setUp(() => start(PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          deferSessionReset: true,
          preservePreparedStatements: preserve)));
      tearDown(() async {
        if (!skip) await pool.close();
      });

      for (final batch in [false, true]) {
        check('survives an encoding failure (batch: $batch)', () async {
          await withPostgresConnection(
              pool, (e) => _sql(e, "SET application_name = 'previous'"));
          final leased = await pool.acquire();
          final exec = PostgresQueryExecutor(binding!, leased.raw);
          expect(DeferredSessionReset.isPending(leased.raw), isTrue);
          await expectLater(
              batch
                  ? exec.executeBatch(const [
                      PgBatchQuery(r'SELECT $1', [_bad])
                    ])
                  : _sql(exec, r'SELECT $1', [_bad]),
              throwsArgumentError);
          // The same flavour went back; mark it again for the next statement.
          expect(
              DeferredSessionReset.take(leased.raw),
              same(preserve
                  ? DeferredSessionReset.preservingPrepared
                  : DeferredSessionReset.full));
          DeferredSessionReset.mark(leased.raw, preservePrepared: preserve);
          expect(
              await _one(
                  exec, "SELECT current_setting('application_name') AS v"),
              isNot('previous'));
          await leased.release();
        });
      }

      final refused = <String, Future<Object?> Function(PostgresQueryExecutor)>{
        'extended': (e) => _sql(e, r'SELECT $1', [const Param.int4(1)]),
        'simple': (e) => _sql(e, 'SELECT 1'),
        'batch': (e) => e.executeBatch(const [PgBatchQuery('SELECT 1')]),
        'multi-read': (e) => e.executeMultiRead(['SELECT 1']),
      };

      for (final MapEntry(key: name, value: send) in refused.entries) {
        check('survives a refused submit: $name', () async {
          await withPostgresConnection(
              pool, (e) => _sql(e, "SET application_name = 'previous'"));
          final leased = await pool.acquire();
          // Takes the slot without taking the reset.
          final busy = PostgresQueryExecutor(binding!, leased.raw,
              applyDeferredReset: false);
          final exec = PostgresQueryExecutor(binding, leased.raw);
          final running = _sql(busy, 'SELECT pg_sleep(0.3)');
          await expectLater(send(exec), throwsA(isA<QueryFailedException>()));
          expect(DeferredSessionReset.isPending(leased.raw), isTrue);
          await running;
          expect(
              await _one(
                  exec, "SELECT current_setting('application_name') AS v"),
              isNot('previous'));
          await leased.release();
        });
      }
    });
  }
}
