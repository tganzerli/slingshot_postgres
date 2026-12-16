/// COPY sent through the batch path (`pool_submit_batch`) or through the
/// statement cache (`pool_submit_query_cached`, its one-statement case).
///
/// COPY is unsupported on these paths. In a COPY state libpq returns a new
/// PGRES_COPY_* result on every PQgetResult and never NULL, with PQisBusy
/// false, so a drain loop that does not stop on it spins forever, past the
/// deadline, holding the slot and leaving the backend in COPY with its locks.
/// Like the Simple path (`simple_trailing_drain_test.dart`), the worker must
/// reconnect at once and report the session as lost. "At once" is checked
/// from a second pool while the slot is still leased. Requires the dev
/// Postgres; skips if the native library or the server is missing.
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

const _table = 'batch_copy_spin';

Future<int> _pid(PostgresQueryExecutor exec) async {
  final rs = await exec.execute('SELECT pg_backend_pid() AS p');
  try {
    return rs.row(0).getInt('p')!;
  } finally {
    rs.release();
  }
}

Future<bool> _backendGone(PostgresBinding b, int pid) async {
  final observer = PostgresConnectionPool.withBinding(
    b,
    PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
  );
  await observer.start();
  try {
    for (var i = 0; i < 20; i++) {
      final leased = await observer.acquire();
      try {
        final rs = await PostgresQueryExecutor(b, leased.raw).execute(
            'SELECT count(*)::int4 AS n FROM pg_stat_activity WHERE pid = $pid');
        final n = rs.row(0).getInt('n');
        rs.release();
        if (n == 0) return true;
      } finally {
        await leased.release();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  } finally {
    await observer.close();
  }
}

/// How the COPY reaches the worker.
enum _Route {
  /// `executeBatch` with the COPY as its only item, cache off (unnamed).
  batchSolo,

  /// `executeBatch` with the COPY as the 2nd of 3 items, cache off.
  batchMiddle,

  /// `executeBatch` with the COPY as the 2nd of 3 items, cache on.
  batchMiddleCached,

  /// `execute` through the statement cache (Extended, forced by binary).
  executeCached,
}

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }
  if (binding == null || binding.poolSubmitBatch == null) {
    test('skipped (native library not built or older than MINOR 8)', () {
      markTestSkipped('libnative_db with ABI MINOR 8 not available');
    });
    return;
  }
  final b = binding;

  final pools = <PostgresConnectionPool>[];
  tearDown(() async {
    for (final p in pools) {
      await p.close();
    }
    pools.clear();
  });

  Future<PostgresConnectionPool?> open(bool cached) async {
    final pool = PostgresConnectionPool.withBinding(
        b,
        PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          acquireTimeout: const Duration(seconds: 3),
          preservePreparedStatements: true,
          statementCacheSize: cached ? 8 : 0,
        ));
    try {
      await pool.start();
    } on NativePoolStartupException {
      markTestSkipped(
          'Postgres not reachable — start PostgreSQL at localhost:5432');
      return null;
    }
    pools.add(pool);
    return pool;
  }

  final copies = {
    'TO STDOUT': 'COPY (SELECT 1) TO STDOUT',
    'FROM STDIN': 'COPY $_table FROM STDIN',
  };
  for (final copy in copies.entries) {
    for (final route in _Route.values) {
      for (final withTimeout in [false, true]) {
        test(
            'COPY ${copy.key} via ${route.name} resets the slot at once '
            '(timeout: $withTimeout)', () async {
          final cached = route == _Route.batchMiddleCached ||
              route == _Route.executeCached;
          final pool = await open(cached);
          if (pool == null) return;
          final leased = await pool.acquire();
          late int oldPid;
          try {
            final setup = PostgresQueryExecutor(b, leased.raw);
            (await setup.execute('CREATE TABLE IF NOT EXISTS $_table (n int)'))
                .release();
            oldPid = await _pid(setup);
            final exec = PostgresQueryExecutor(b, leased.raw,
                timeout: withTimeout ? const Duration(seconds: 2) : null,
                statementCache: cached);
            final item = PgBatchQuery(copy.value);
            final before = PgBatchQuery(
                r'SELECT ($1::int4 + 1)::text AS v', [Param.int4(1)]);
            const after = PgBatchQuery('SELECT 3::text AS v');
            final Future<Object?> call = switch (route) {
              _Route.batchSolo => exec.executeBatch([item]),
              _Route.batchMiddle ||
              _Route.batchMiddleCached =>
                exec.executeBatch([before, item, after]),
              _Route.executeCached =>
                exec.execute(copy.value, binaryResult: true),
            };
            await expectLater(call, throwsA(isA<ConnectionLostException>()));
            // Slot still leased: nothing has run on it since the failure.
            expect(await _backendGone(b, oldPid), isTrue,
                reason: 'the old backend must be gone before the slot is '
                    'used again, not left in COPY');
          } finally {
            await leased.release();
          }
          final again = await pool.acquire();
          try {
            expect(
                await _pid(PostgresQueryExecutor(b, again.raw)), isNot(oldPid),
                reason: 'the slot runs on a new backend');
          } finally {
            await again.release();
          }
        }, timeout: const Timeout(Duration(seconds: 20)));
      }
    }
  }

  tearDownAll(() async {
    final p = PostgresConnectionPool.withBinding(
      b,
      PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    );
    try {
      await p.start();
    } catch (_) {
      return;
    }
    final leased = await p.acquire();
    try {
      (await PostgresQueryExecutor(b, leased.raw)
              .execute('DROP TABLE IF EXISTS $_table'))
          .release();
    } finally {
      await leased.release();
      await p.close();
    }
  });
}
