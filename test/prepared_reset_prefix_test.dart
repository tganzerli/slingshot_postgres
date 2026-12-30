/// Integration tests for the named reset prefix (ABI MINOR 10,
/// `pool_set_named_prefixes`): with `deferSessionReset` and
/// `preservePreparedStatements`, the reset statements ride the first
/// Extended statement of a borrow as named prepared statements (`_rp…`),
/// prepared once per session.
///
/// One-connection pools, so `pg_prepared_statements` shows what the worker
/// prepared on the session. The inspection queries are parameterless
/// (Simple protocol: they never carry a named prefix themselves). Requires
/// the dev Postgres; skips if the native lib or the server is missing.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/postgres/session_reset.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

/// The names of the reset statements prepared on the session, in order.
const _namesSql = 'SELECT coalesce(string_agg(name, \',\' ORDER BY name), '
    "'') AS v FROM pg_prepared_statements WHERE name LIKE '\\_rp%'";

/// Session state the reset must clear, as text: a GUC and a temp table.
const _stateSql = "SELECT \$1::text || current_setting('work_mem') || '|' || "
    "(to_regclass('pg_temp.rp_probe') IS NOT NULL)::text AS v";
const _clean = '4MB|false';

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }
  if (binding == null || binding.poolSubmitQueryParamsPrefixedN == null) {
    test('skipped (native library not built, or older than ABI MINOR 6)', () {
      markTestSkipped('libnative_db MINOR 6 not available');
    });
    return;
  }
  final b = binding;

  final pools = <PostgresConnectionPool>[];
  tearDown(() async {
    DeferredSessionReset.debugFailingPrefix = false;
    DeferredSessionReset.debugUnnamedPrefix = false;
    for (final p in pools) {
      await p.close();
    }
    pools.clear();
  });

  Future<PostgresConnectionPool?> open({
    bool defer = true,
    bool preserve = true,
    int cache = 0,
  }) async {
    final pool = PostgresConnectionPool.withBinding(
        b,
        PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          acquireTimeout: const Duration(seconds: 3),
          deferSessionReset: defer,
          preservePreparedStatements: preserve,
          statementCacheSize: cache,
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

  // First column of the first row as text (`v`), or null.
  Future<String?> one(PostgresQueryExecutorContract exec, String sql,
      [List<Param> params = const []]) async {
    final rs = await exec.execute(sql, params: params);
    try {
      return rs.rowCount > 0 ? rs.row(0).getString('v') : null;
    } finally {
      rs.release();
    }
  }

  // Leaves state the reset must clear.
  Future<void> dirty(PostgresConnectionPool pool) =>
      withPostgresConnection(pool, (exec) async {
        (await exec.execute("SET work_mem = '77MB'")).release();
        (await exec.execute('CREATE TEMP TABLE rp_probe (x int)')).release();
      });

  // One borrow whose first statement is Extended (it carries the reset);
  // returns that statement's value and the `_rp` names after it.
  Future<(String?, String?)> extendedThenNames(PostgresConnectionPool pool) =>
      withPostgresConnection(pool, (exec) async {
        final v = await one(exec, _stateSql, [const Param.text('')]);
        return (v, await one(exec, _namesSql));
      });

  List<String> split(String? names) =>
      names == null || names.isEmpty ? const [] : names.split(',');

  // `_rp<token>_<generation>_<index>`: the part before the generation.
  String tokenPrefix(String name) =>
      name.substring(0, name.indexOf('_', 3) + 1);

  test('two connections never use the same reset statement name', () async {
    final first = await open();
    final second = await open();
    if (first == null || second == null) return;
    await dirty(first);
    await dirty(second);
    final (_, names) = await extendedThenNames(first);
    final (_, other) = await extendedThenNames(second);
    expect(split(names), hasLength(7));
    expect(split(names).toSet().intersection(split(other).toSet()), isEmpty);
  });

  test('the reset rides as seven named statements, prepared once', () async {
    final pool = await open();
    if (pool == null) return;
    await dirty(pool);
    final (v1, names1) = await extendedThenNames(pool);
    expect(v1, _clean);
    expect(split(names1), hasLength(7));
    expect(split(names1), everyElement(matches(r'^_rp[0-9a-f]{16}_0_[0-6]$')));

    await dirty(pool);
    final (v2, names2) = await extendedThenNames(pool);
    expect(v2, _clean);
    expect(names2, names1, reason: 'the second reset reuses the statements');
  });

  test('a batch as the first dispatch carries the named reset', () async {
    final pool = await open(cache: 8);
    if (pool == null) return;
    await dirty(pool);
    await withPostgresConnection(pool, (exec) async {
      final sets = await (exec as PostgresBatchExecutor).executeBatch([
        PgBatchQuery(_stateSql, [const Param.text('')])
      ]);
      try {
        expect(sets.single.row(0).getString('v'), _clean);
      } finally {
        for (final s in sets) {
          s.release();
        }
      }
      // Nothing Extended ran on this session before the batch.
      expect(split(await one(exec, _namesSql)), hasLength(7));
    });
  });

  test('a transaction with the reset pending: its BEGIN stays unnamed',
      () async {
    final pool = await open();
    if (pool == null) return;
    for (var i = 0; i < 2; i++) {
      await dirty(pool);
      final v = await withTransaction(
          pool, (exec) => one(exec, _stateSql, [const Param.text('')]));
      expect(v, _clean, reason: 'round $i');
    }
    await withPostgresConnection(pool, (exec) async {
      expect(split(await one(exec, _namesSql)), hasLength(7));
      expect(
          await one(
              exec,
              'SELECT count(*)::text AS v FROM pg_prepared_statements '
              r"WHERE name LIKE '\_rp%' AND statement IN ('BEGIN', 'COMMIT')"),
          '0');
    });
  });

  test('a failed Parse of a named prefix recovers and moves to new names',
      () async {
    final pool = await open();
    if (pool == null) return;
    await dirty(pool);
    final (_, seeded) = await extendedThenNames(pool);
    final token = tokenPrefix(split(seeded).first);
    // The caller drops the statements and takes the name the second one gets
    // in the next generation.
    await withPostgresConnection(pool, (exec) async {
      (await exec.execute('DEALLOCATE ALL')).release();
      (await exec.execute('PREPARE "${token}1_1" AS SELECT 1')).release();
      (await exec.execute("SET work_mem = '77MB'")).release();
    });
    // This borrow's named reset is gone (26000): generation 1.
    final (v0, _) = await extendedThenNames(pool);
    expect(v0, _clean);
    await dirty(pool);
    // Parse of the taken name fails (42P05): the prefix fails, the executor
    // recovers with the standalone reset and re-runs the statement.
    final (v, names) = await extendedThenNames(pool);
    expect(v, _clean);
    // `_1_1` is the caller's own statement; `_1_0` is the connector's, left
    // from the Parse that succeeded before the failure (the old generation
    // is not closed, see `named_prefix_result`).
    expect(split(names), ['${token}1_0', '${token}1_1']);
    await dirty(pool);
    final (v2, again) = await extendedThenNames(pool);
    expect(v2, _clean);
    expect(split(again).where((n) => n.startsWith('${token}2_')), hasLength(7));
  });

  test('the statement cache and the batch carry the named reset too', () async {
    final pool = await open(cache: 8);
    if (pool == null) return;
    await dirty(pool);
    final (v, names) = await extendedThenNames(pool);
    expect(v, _clean);
    expect(split(names), hasLength(7));

    await dirty(pool);
    await withPostgresConnection(pool, (exec) async {
      final sets = await (exec as PostgresBatchExecutor).executeBatch([
        PgBatchQuery(_stateSql, [const Param.text('')])
      ]);
      try {
        expect(sets.single.row(0).getString('v'), _clean);
      } finally {
        for (final s in sets) {
          s.release();
        }
      }
      expect(split(await one(exec, _namesSql)), hasLength(7));
    });
  });

  for (final (name, defer, preserve) in [
    ('the full deferred reset', true, false),
    ('preserving prepared statements without deferring', false, true),
  ]) {
    test('nothing is named with $name', () async {
      final pool = await open(defer: defer, preserve: preserve);
      if (pool == null) return;
      await dirty(pool);
      final (v, names) = await extendedThenNames(pool);
      expect(v, _clean);
      expect(names, '');
    });
  }

  test('debugUnnamedPrefix keeps the reset unnamed', () async {
    DeferredSessionReset.debugUnnamedPrefix = true;
    final pool = await open();
    if (pool == null) return;
    await dirty(pool);
    final (v, names) = await extendedThenNames(pool);
    expect(v, _clean);
    expect(names, '');
  });

  test(
      'a DEALLOCATE ALL by the caller: the next borrow recovers and '
      'prepares under new names', () async {
    final pool = await open();
    if (pool == null) return;
    await dirty(pool);
    final (_, before) = await extendedThenNames(pool);
    expect(split(before), hasLength(7));
    await withPostgresConnection(pool, (exec) async {
      (await exec.execute("SET work_mem = '77MB'")).release();
      (await exec.execute('DEALLOCATE ALL')).release();
    });
    // The named reset fails (26000) and the executor recovers with the
    // standalone reset, then re-runs the statement.
    final (v, after) = await extendedThenNames(pool);
    expect(v, _clean);
    expect(split(after), isEmpty,
        reason: 'the recovery reset is unnamed and the statements are gone');
    // The borrow after that prepares again, under the next generation.
    await dirty(pool);
    final (v2, again) = await extendedThenNames(pool);
    expect(v2, _clean);
    expect(split(again), hasLength(7));
    expect(split(again),
        everyElement(startsWith('${tokenPrefix(split(before).first)}1_')));
  });

  test('a terminated backend: the next borrow prepares on the new session',
      () async {
    final pool = await open();
    final killer = await open(defer: false, preserve: false);
    if (pool == null || killer == null) return;
    await dirty(pool);
    final (_, before) = await extendedThenNames(pool);
    expect(split(before), hasLength(7));
    final pid = await withPostgresConnection(
        pool, (exec) => one(exec, 'SELECT pg_backend_pid()::text AS v'));
    await withPostgresConnection(killer, (exec) async {
      (await exec.execute('SELECT pg_terminate_backend($pid)')).release();
    });
    try {
      await extendedThenNames(pool);
    } on ConnectionLostException {
      // expected on the dead socket
    }
    await dirty(pool);
    final (v, after) = await extendedThenNames(pool);
    expect(v, _clean);
    expect(split(after), hasLength(7));
    // A new generation: behind a pooler the old names may still exist.
    expect(split(after).toSet().intersection(split(before).toSet()), isEmpty);
  });

  test('a failure inside the named prefix recovers', () async {
    final pool = await open();
    if (pool == null) return;
    await dirty(pool);
    await extendedThenNames(pool);
    await dirty(pool);
    DeferredSessionReset.debugFailingPrefix = true;
    final (v, _) = await extendedThenNames(pool);
    expect(v, _clean);
  });
}
