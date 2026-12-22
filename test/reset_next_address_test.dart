/// A reconnect must reach the same addresses as the first connection.
///
/// The worker used to call `PQresetPoll` before the socket was ready. With
/// the first address refusing, the refusal then arrived after libpq had taken
/// the connection as established, and the reset failed without trying the
/// next address.
///
/// The refusal case only fails on the old code where the refusal arrives
/// after `connect()` returns: macOS on `::1`, or Linux over a network with
/// latency. On Linux loopback it passes either way.
///
/// Requires the dev Postgres; skips if the native lib or the server is
/// missing.
library;

import 'dart:io';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

String _value(String key, String fallback) =>
    RegExp('(?:^| )$key=(\\S+)').firstMatch(_connInfo)?.group(1) ?? fallback;

/// The dev conninfo with [port] on IPv6 loopback as a first address: on macOS
/// `127.0.0.1` refuses inside `connect()` and would hide the fault. libpq
/// keeps the last value of a repeated key.
String _withFirstAddress(int port) => '$_connInfo connect_timeout=2 '
    'host=::1,${_value('host', 'localhost')} '
    'port=$port,${_value('port', '5432')}';

Future<PostgresConnectionPool?> _open(String connInfo) async {
  try {
    loadNativeDb();
  } on StateError {
    markTestSkipped('libnative_db not available');
    return null;
  }
  final pool = PostgresConnectionPool(PoolConfig(
    connInfo: connInfo,
    minSize: 1,
    maxSize: 1,
    acquireTimeout: const Duration(seconds: 10),
  ));
  try {
    await pool.start();
  } on NativePoolStartupException {
    markTestSkipped(
        'Postgres not reachable — start PostgreSQL at localhost:5432');
    return null;
  }
  return pool;
}

Future<void> _kill(PostgresConnectionPool pool) =>
    withPostgresConnection(pool, (exec) async {
      (await exec.execute('SELECT pg_terminate_backend(pg_backend_pid())'))
          .release();
    });

void main() {
  test('a reconnect moves on when the first address refuses', () async {
    // Bound and closed: nothing listens there any more.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final closedPort = probe.port;
    await probe.close();

    final pool = await _open(_withFirstAddress(closedPort));
    if (pool == null) return;
    addTearDown(pool.close);

    await expectLater(_kill(pool), throwsA(isA<ConnectionLostException>()));
    final value = await withPostgresConnection(pool, (exec) async {
      final rs = await exec.execute('SELECT 42 AS v');
      try {
        return rs.row(0).getInt('v');
      } finally {
        rs.release();
      }
    });
    expect(value, 42);
  });
}
