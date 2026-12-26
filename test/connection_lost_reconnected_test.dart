/// `ConnectionLostException.reconnected` says whether the slot was already
/// back when the loss was surfaced: `true` with the server reachable, `false`
/// when the reconnect attempt is refused.
///
/// Requires Docker Postgres (`docker/postgres/`); skipped only when the native
/// library is not built.
library;

import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:test/test.dart';

import 'support/stall_proxy.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _kill = 'SELECT pg_terminate_backend(pg_backend_pid())';

bool _canLoadNative() {
  try {
    loadNativeDb();
    return true;
  } on StateError {
    return false;
  }
}

Future<PostgresConnectionPool> _openPool(String connInfo) async {
  final binding = PostgresBinding(loadNativeDb());
  binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  final pool = PostgresConnectionPool.withBinding(
      binding, PoolConfig(connInfo: connInfo, minSize: 1, maxSize: 1));
  await pool.start();
  return pool;
}

Matcher _lost({required bool reconnected, String? sql}) {
  var matcher = isA<ConnectionLostException>()
      .having((e) => e.reconnected, 'reconnected', reconnected)
      .having(
          (e) => e.toString(),
          'toString()',
          contains(reconnected
              ? '(slot reconnected;'
              : '(slot not yet reconnected;'));
  if (sql != null) matcher = matcher.having((e) => e.sql, 'sql', sql);
  return throwsA(matcher);
}

/// How a unit of work can be ended after the loss, and the SQL each names.
final _endings =
    <String, (String, Future<Object?> Function(PostgresUnitOfWork))>{
  'commit()': ('COMMIT', (u) => u.commit()),
  'rollback()': ('ROLLBACK', (u) => u.rollback()),
  'commitWith()': (
    'COMMIT',
    (u) => u.commitWith(const PgBatchQuery('SELECT 1'))
  ),
};

void main() {
  if (!_canLoadNative()) {
    test('skipped (native library not built)', () {
      markTestSkipped('libnative_db not available');
    });
    return;
  }

  group('server reachable (requires Docker Postgres)', () {
    late PostgresConnectionPool pool;

    setUp(() async => pool = await _openPool(_connInfo));
    tearDown(() => pool.close());

    test('the loss is reported with the slot reconnected', () async {
      await withPostgresConnection(pool, (e) async {
        await expectLater(e.execute(_kill), _lost(reconnected: true));
        // A refused dispatch repeats the original report.
        await expectLater(
            e.execute('SELECT 1'), _lost(reconnected: true, sql: _kill));
      });
    });

    for (final MapEntry(key: name, value: (sql, end)) in _endings.entries) {
      test('$name after the loss carries the same answer', () async {
        final uow = PostgresUnitOfWork(pool);
        addTearDown(uow.close);
        await uow.begin();
        await expectLater(
            uow.executor.execute(_kill), _lost(reconnected: true));
        await expectLater(end(uow), _lost(reconnected: true, sql: sql));
      });
    }
  });

  group('reconnect refused (requires Docker Postgres)', () {
    late StallProxy proxy;
    late PostgresConnectionPool pool;
    late PostgresConnectionPool direct;

    setUp(() async {
      proxy = (await StallProxy.start(_connInfo))!;
      // libpq takes the last value of a repeated key.
      pool = await _openPool('$_connInfo host=127.0.0.1 port=${proxy.port}');
      direct = await _openPool(_connInfo);
    });

    tearDown(() async {
      await pool.close();
      await direct.close();
      proxy.close();
    });

    /// Ends the backend behind [e] from outside, with the proxy already
    /// refusing the connection the worker will try to open.
    Future<void> cutOff(PostgresQueryExecutorContract e) async {
      final rs = await e.execute('SELECT pg_backend_pid() AS pid');
      final pid = rs.rows.first.getInt('pid')!;
      rs.release();
      await proxy.refuse();
      await withPostgresConnection(direct, (d) async {
        (await d.execute('SELECT pg_terminate_backend($pid, 5000)')).release();
      });
    }

    test('the loss is reported with the slot still down', () async {
      await withPostgresConnection(pool, (e) async {
        await cutOff(e);
        await expectLater(
            e.execute('SELECT 1'), _lost(reconnected: false, sql: 'SELECT 1'));
      });
    });

    for (final MapEntry(key: name, value: (sql, end)) in _endings.entries) {
      test('$name after the loss carries the same answer', () async {
        final uow = PostgresUnitOfWork(pool);
        addTearDown(uow.close);
        await uow.begin();
        await cutOff(uow.executor);
        await expectLater(
            uow.executor.execute('SELECT 1'), _lost(reconnected: false));
        await expectLater(end(uow), _lost(reconnected: false, sql: sql));
      });
    }
  });
}
