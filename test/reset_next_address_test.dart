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

import 'dart:async';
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

Future<int?> _select42(PostgresConnectionPool pool) =>
    withPostgresConnection(pool, (exec) async {
      final rs = await exec.execute('SELECT 42 AS v');
      try {
        return rs.row(0).getInt('v');
      } finally {
        rs.release();
      }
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
    expect(await _select42(pool), 42);
  });

  group('a host that never answers', () {
    // The silent ports refuse while the pool opens, then accept and say
    // nothing: only the reconnect meets them.
    Future<List<int>> freePorts(int count) async {
      final probes = [
        for (var i = 0; i < count; i++)
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0)
      ];
      final ports = [for (final p in probes) p.port];
      for (final p in probes) {
        await p.close();
      }
      return ports;
    }

    Future<void> goSilent(List<int> ports) async {
      for (final port in ports) {
        final server =
            await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
        final accepted = <Socket>[];
        server.listen((s) {
          accepted.add(s);
          s.listen((_) {}, onError: (_) {});
        });
        addTearDown(() async {
          for (final s in accepted) {
            s.destroy();
          }
          await server.close();
        });
      }
    }

    String conninfo(List<int> ports) => '$_connInfo connect_timeout=2 '
        'host=${[
          for (final _ in ports) '127.0.0.1',
          _value('host', 'localhost')
        ].join(',')} '
        'port=${[...ports, _value('port', '5432')].join(',')}';

    for (final count in [1, 2]) {
      test('$count before the live one: the reconnect reaches it', () async {
        final ports = await freePorts(count);
        final pool = await _open(conninfo(ports));
        if (pool == null) return;
        addTearDown(pool.close);
        await goSilent(ports);

        await expectLater(_kill(pool), throwsA(isA<ConnectionLostException>()));
        expect(await _select42(pool), 42);
      });
    }

    test('one that refuses between it and the live one', () async {
      final ports = await freePorts(2);
      final pool = await _open(conninfo(ports));
      if (pool == null) return;
      addTearDown(pool.close);
      await goSilent(ports.sublist(0, 1));

      final watch = Stopwatch()..start();
      await expectLater(_kill(pool), throwsA(isA<ConnectionLostException>()));
      expect(await _select42(pool), 42);
      // One attempt was enough, within its 5 s.
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('closing the pool during the reconnect is safe', () async {
      final ports = await freePorts(1);
      final pool = await _open(conninfo(ports));
      if (pool == null) return;
      await goSilent(ports);

      final killed =
          expectLater(_kill(pool), throwsA(isA<ConnectionLostException>()));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await pool.close();
      await killed;
    });
  });

  test('an error the server reports does not move on to the next host',
      () async {
    // The first connection stops there too: moving on would take the writes
    // of a primary that is out of connections to another server.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final pool = await _open('$_connInfo connect_timeout=2 '
        'host=127.0.0.1,${_value('host', 'localhost')} '
        'port=$port,${_value('port', '5432')}');
    if (pool == null) return;
    addTearDown(pool.close);

    var refused = 0;
    final full = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    addTearDown(full.close);
    full.listen((s) {
      s.listen((data) {
        if (data.length == 8) {
          s.add('N'.codeUnits); // no TLS or GSS here
          return;
        }
        refused++;
        final fields = 'SFATAL\x00VFATAL\x00C53300\x00'
                'Mtoo many clients\x00\x00'
            .codeUnits;
        s.add([0x45, 0, 0, 0, fields.length + 4, ...fields]);
        s.close();
      }, onError: (_) {});
    });

    await expectLater(_kill(pool), throwsA(isA<ConnectionLostException>()));
    await expectLater(_select42(pool), throwsA(isA<ConnectionLostException>()));
    expect(refused, isPositive);

    await full.close();
    expect(await _select42(pool), 42);
  });
}
