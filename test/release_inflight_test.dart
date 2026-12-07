/// A connection goes back to the pool only when nothing is using it, and
/// nothing uses it afterwards. Requires the dev Postgres; skips otherwise.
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

const _table = 'release_inflight';
const _slow = 'INSERT INTO $_table SELECT 1 FROM pg_sleep(0.3)';

Future<void> _sql(PostgresQueryExecutorContract e, String s) async =>
    (await e.execute(s)).release();

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  PoolConfig config(String mode) => switch (mode) {
        'deferred reset' => PoolConfig(
            connInfo: _connInfo,
            minSize: 1,
            maxSize: 1,
            deferSessionReset: true),
        'no reset' => PoolConfig(
            connInfo: _connInfo,
            minSize: 1,
            maxSize: 1,
            sessionResetQuery: null),
        'custom reset' => PoolConfig(
            connInfo: _connInfo,
            minSize: 1,
            maxSize: 1,
            sessionResetQuery: 'RESET ALL'),
        _ => PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
      };

  const modes = ['default reset', 'deferred reset', 'no reset', 'custom reset'];
  for (final mode in modes) {
    group(mode, () {
      late PostgresConnectionPool pool;
      var skip = binding == null;

      setUp(() async {
        if (skip) return;
        pool = PostgresConnectionPool.withBinding(binding!, config(mode));
        try {
          await pool.start();
        } on NativePoolStartupException {
          skip = true;
          return;
        }
        await withPostgresConnection(pool, (e) async {
          await _sql(e, 'DROP TABLE IF EXISTS $_table');
          await _sql(
              e,
              'CREATE TABLE $_table (id int, '
              'u int UNIQUE DEFERRABLE INITIALLY DEFERRED)');
        });
      });

      tearDown(() async {
        PostgresQueryExecutor.debugForceSequentialBatch = false;
        if (skip) return;
        await withPostgresConnection(
            pool, (e) => _sql(e, 'DROP TABLE IF EXISTS $_table'));
        await pool.close();
      });

      // Two transactions on the single connection first: a leftover open
      // transaction would be committed by them.
      Future<int> rows() async {
        await withTransaction(pool, (e) => _sql(e, 'SELECT 1'));
        return withTransaction(pool, (e) async {
          final rs = await e.execute('SELECT count(*)::int FROM $_table');
          final n = rs.rows.first.getInt(0)!;
          rs.release();
          return n;
        });
      }

      void scenario(String name, Future<void> Function() body) {
        test(name, () async {
          if (skip) {
            markTestSkipped('native library or Postgres not available');
            return;
          }
          await body();
        });
      }

      for (final end in ['close', 'rollback', 'commit']) {
        scenario('$end() with a statement in flight persists nothing',
            () async {
          final uow = PostgresUnitOfWork(pool);
          await uow.begin();
          await _sql(uow.executor, 'SELECT 1');
          final slow = _sql(uow.executor, _slow);
          slow.ignore();
          // rollback() and commit() are refused while the statement runs.
          try {
            await switch (end) {
              'close' => uow.close(),
              'rollback' => uow.rollback(),
              _ => uow.commit(),
            };
            expect(end, 'close', reason: '$end() must report the failure');
          } on QueryFailedException {
            expect(end, isNot('close'));
          }
          await slow;
          expect(uow.isActive, isFalse);
          expect(await rows(), 0);
        });
      }

      scenario('withPostgresConnection waits for a statement not awaited',
          () async {
        late Future<void> slow;
        var done = false;
        await withPostgresConnection(pool, (e) async {
          slow = _sql(e, _slow).then((_) => done = true);
        });
        expect(done, isTrue);
        await slow;
        expect(await rows(), 1); // autocommit
      });

      scenario('a sequential batch under way finishes before the release',
          () async {
        PostgresQueryExecutor.debugForceSequentialBatch = true;
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await _sql(uow.executor, 'SELECT 1');
        final batch = (uow.executor as PostgresBatchExecutor)
            .executeBatch(const [PgBatchQuery(_slow), PgBatchQuery(_slow)]);
        await uow.close();
        for (final rs in await batch) {
          rs.release();
        }
        expect(await rows(), 0);
      });

      for (final end in ['commit', 'rollback', 'commitWith', 'connection']) {
        scenario('an executor kept after $end refuses to send', () async {
          late PostgresQueryExecutor kept;
          if (end == 'connection') {
            await withPostgresConnection(
                pool, (e) async => kept = e as PostgresQueryExecutor);
          } else {
            final uow = PostgresUnitOfWork(pool);
            await uow.begin();
            kept = uow.executor as PostgresQueryExecutor;
            await _sql(kept, 'SELECT 1');
            switch (end) {
              case 'commit':
                await uow.commit();
              case 'rollback':
                await uow.rollback();
              default:
                (await uow.commitWith(const PgBatchQuery('SELECT 1')))
                    .release();
            }
          }
          final refused = throwsA(isA<TransactionStateError>());
          const insert = 'INSERT INTO $_table VALUES (9)';
          await expectLater(kept.execute(insert), refused);
          await expectLater(
              kept.executeBatch(const [PgBatchQuery(insert)]), refused);
          await expectLater(kept.executeMultiRead([insert]), refused);
          await expectLater(kept.executePipeline([insert]), refused);
          expect(await rows(), 0);
        });
      }

      scenario('the error of the body survives a refused rollback', () async {
        late Future<void> slow;
        await expectLater(
            withTransaction(pool, (e) async {
              await _sql(e, 'SELECT 1');
              slow = _sql(e, _slow);
              slow.ignore();
              throw ArgumentError('original');
            }),
            throwsArgumentError);
        await slow;
        expect(await rows(), 0);
      });

      scenario('the error of a failed COMMIT reaches the caller', () async {
        await expectLater(
            withTransaction(pool, (e) async {
              await _sql(e, 'INSERT INTO $_table VALUES (1, 1), (2, 1)');
            }),
            throwsA(isA<QueryFailedException>()));
        expect(await rows(), 0);
      });
    });
  }
}
