/// COPY sent through the uncached Extended paths: `execute` forced onto the
/// Extended protocol (`binaryResult: true`, no prefix) and `execute` with a
/// prefix riding the same pipeline (deferred BEGIN, pending session reset).
///
/// COPY is unsupported on these paths. In a COPY state libpq returns a new
/// PGRES_COPY_* result on every PQgetResult and never NULL, with PQisBusy
/// false. Without a prefix the result used to reach the Dart decoder, which
/// broke on it and handed the slot back still in COPY; with a prefix the
/// worker's drain loop spun past the deadline, holding the slot. Like the
/// Simple and batch paths (`simple_trailing_drain_test.dart`,
/// `batch_copy_test.dart`), the worker must reconnect at once and report
/// the session as lost. "At once" is checked from a second pool while the
/// slot is still leased. Requires the dev Postgres; skips if the native
/// library or the server is missing.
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

const _table = 'extended_copy_spin';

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

/// How the COPY reaches the worker. Every route forces the Extended
/// protocol with `binaryResult: true`: COPY takes no bind parameters, and
/// without parameters or binary results `execute` goes the Simple way.
enum _Route {
  /// No prefix: `execute_single_params`.
  plain,

  /// Deferred BEGIN as the one prefix: `execute_prefixed_params`.
  deferredBegin,

  /// Pending session reset as N prefixes: `execute_prefixed_params`.
  pendingReset,

  /// Pending reset run standalone (Simple), then the deferred BEGIN as the
  /// prefix: the older-library fallback of `execute_prefixed_params`.
  standaloneResetThenBegin,
}

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }
  if (binding == null || binding.poolSubmitQueryParamsPrefixedN == null) {
    test('skipped (native library not built or older than MINOR 6)', () {
      markTestSkipped('libnative_db with ABI MINOR 6 not available');
    });
    return;
  }
  final b = binding;

  final pools = <PostgresConnectionPool>[];
  tearDown(() async {
    PostgresQueryExecutor.debugForceStandaloneReset = false;
    for (final p in pools) {
      await p.close();
    }
    pools.clear();
  });

  Future<PostgresConnectionPool?> open() async {
    final pool = PostgresConnectionPool.withBinding(
        b,
        PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          acquireTimeout: const Duration(seconds: 3),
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
          final pool = await open();
          if (pool == null) return;
          final leased = await pool.acquire();
          late int oldPid;
          try {
            final setup = PostgresQueryExecutor(b, leased.raw);
            (await setup.execute('CREATE TABLE IF NOT EXISTS $_table (n int)'))
                .release();
            oldPid = await _pid(setup);
            if (route == _Route.pendingReset ||
                route == _Route.standaloneResetThenBegin) {
              DeferredSessionReset.mark(leased.raw);
            }
            PostgresQueryExecutor.debugForceStandaloneReset =
                route == _Route.standaloneResetThenBegin;
            final exec = PostgresQueryExecutor(b, leased.raw,
                timeout: withTimeout ? const Duration(seconds: 2) : null,
                deferredBegin: route == _Route.deferredBegin ||
                    route == _Route.standaloneResetThenBegin);
            await expectLater(exec.execute(copy.value, binaryResult: true),
                throwsA(isA<ConnectionLostException>()));
            // Slot still leased: nothing has run on it since the failure.
            expect(await _backendGone(b, oldPid), isTrue,
                reason: 'the old backend must be gone before the slot is '
                    'used again, not left in COPY');
          } finally {
            PostgresQueryExecutor.debugForceStandaloneReset = false;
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

  // The worker now drains the uncached Extended path before it notifies.
  // The success path must still hand back the row, and leave nothing on the
  // connection for the next query on the same slot.
  for (final withTimeout in [false, true]) {
    test('parameterised execute still returns its rows (timeout: $withTimeout)',
        () async {
      final pool = await open();
      if (pool == null) return;
      final leased = await pool.acquire();
      try {
        final exec = PostgresQueryExecutor(b, leased.raw,
            timeout: withTimeout ? const Duration(seconds: 2) : null);
        final rs = await exec.execute(
            r'SELECT ($1::int4 + 1) AS v, $2::text AS s',
            params: [Param.int4(41), Param.text('x')]);
        expect(rs.rows.length, 1);
        expect(rs.row(0).getInt('v'), 42);
        expect(rs.row(0).getString('s'), 'x');
        rs.release();
        final bin =
            await exec.execute('SELECT 7::int4 AS n', binaryResult: true);
        expect(bin.row(0).getInt('n'), 7);
        bin.release();
        final next = await exec.execute('SELECT 2::int4 AS n');
        expect(next.row(0).getInt('n'), 2,
            reason: 'the connection is clean for the next dispatch');
        next.release();
      } finally {
        await leased.release();
      }
    }, timeout: const Timeout(Duration(seconds: 20)));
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
