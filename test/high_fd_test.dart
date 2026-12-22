/// The worker must keep working when the connection's socket gets a
/// descriptor at or above `FD_SETSIZE` (1024).
///
/// It used to wait with `select()`, whose `fd_set` only holds descriptors
/// below that value. In a server with more than a thousand files or sockets
/// open, `FD_SET` wrote past the set on the stack: the published Linux
/// library (built with `_FORTIFY_SOURCE`) aborted the process on the first
/// query, one built without it could crash later, and on macOS every query
/// failed with a lost connection.
///
/// The scenario runs in a child process, since the regression kills it.
/// Requires the dev Postgres; skips if the native lib or the server is
/// missing, or if the descriptor limit cannot be raised.
library;

import 'dart:io';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _descriptors = 2500;
const _descriptorLimit = 8192;

const _cases = [
  'reconnect',
  'simple',
  'parameterised',
  'prefixed',
  'cached',
  'pipeline',
  'multi-read',
  'large send',
  'all',
];

void main() {
  test('queries, timeouts and reconnects work above FD_SETSIZE', () async {
    try {
      loadNativeDb();
    } on StateError {
      markTestSkipped('libnative_db not available');
      return;
    }
    final pool = PostgresConnectionPool(
        PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
    try {
      await pool.start();
    } on NativePoolStartupException {
      markTestSkipped(
          'Postgres not reachable — start PostgreSQL at localhost:5432');
      return;
    }
    await pool.close();

    final limit = await Process.run(
        'sh', ['-c', 'ulimit -n $_descriptorLimit && ulimit -n']);
    if (limit.exitCode != 0) {
      markTestSkipped('cannot raise the descriptor limit: ${limit.stderr}');
      return;
    }

    final child = await Process.start('sh', [
      '-c',
      'ulimit -n $_descriptorLimit && exec "\$@"',
      'sh',
      Platform.resolvedExecutable,
      'test/support/high_fd_child.dart',
      _connInfo,
      '$_descriptors',
    ]);
    // A hung worker must not leave the child behind with its connection.
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    final stdoutText = child.stdout.transform(systemEncoding.decoder).join();
    final stderrText = child.stderr.transform(systemEncoding.decoder).join();
    final exitCode = await child.exitCode;
    final out = await stdoutText;
    final reason = 'exit $exitCode\n$out\n${await stderrText}';
    expect(exitCode, 0, reason: reason);
    expect(
        out.split('\n').where((l) => l.startsWith('ok ')).toList(),
        [
          for (final c in _cases) 'ok $c',
        ],
        reason: reason);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
