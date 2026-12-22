/// Child process of `high_fd_test.dart`: fills the descriptor table past
/// `FD_SETSIZE` (1024) and then drives every worker path that waits on the
/// connection's socket. Prints one `ok <case>` line per case; the parent
/// checks them, because a regression kills this process.
library;

import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';

typedef _Statement = Future<void> Function(PostgresQueryExecutor exec);

Future<void> main(List<String> args) async {
  final connInfo = args[0];
  final descriptors = int.parse(args[1]);

  final binding = PostgresBinding(loadNativeDb());
  binding.initDartApi(ffi.NativeApi.initializeApiDLData);

  // The overflow is undefined behaviour, and what is open decides how it
  // shows: idle sockets crash an unfortified Linux build, always-ready files
  // make the macOS one lose the connection. Hold both.
  final sockets = <RawDatagramSocket>[];
  final files = <RandomAccessFile>[];
  for (var i = 0; i < descriptors ~/ 2; i++) {
    files.add(File('/dev/null').openSync());
    sockets.add(await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0));
  }

  // Without this the test could pass on a low descriptor and prove nothing:
  // the kernel hands out the lowest free one.
  final before = _openDescriptors();
  final pool = await _open(binding, connInfo);
  final added = _openDescriptors().difference(before);
  if (added.isEmpty || added.any((fd) => fd < 1024)) {
    throw StateError('the connection is not above FD_SETSIZE: $added');
  }

  await _reconnect(binding, pool);
  print('ok reconnect');

  await _path(binding, connInfo, 'simple',
      run: (e, s) => _run(e, 'SELECT pg_sleep($s)'));
  await _path(binding, connInfo, 'parameterised', run: _sleepParam);
  await _path(binding, connInfo, 'prefixed',
      deferredBegin: true, run: _sleepParam);
  await _path(binding, connInfo, 'cached', cache: 8, run: _sleepParam);
  await _path(binding, connInfo, 'pipeline',
      run: (e, s) => e.executePipeline(['SELECT pg_sleep($s)', 'SELECT 1']));
  await _path(binding, connInfo, 'multi-read', run: (e, s) async {
    for (final rs
        in await e.executeMultiRead(['SELECT pg_sleep($s)', 'SELECT 1'])) {
      rs.release();
    }
  });

  // Larger than the socket's send buffer, so the flush has to wait too.
  final leased = await pool.acquire();
  final big = 'x' * (16 << 20);
  final rs = await PostgresQueryExecutor(binding, leased.raw)
      .execute(r'SELECT length($1::text) AS v', params: [Param.text(big)]);
  if (rs.row(0).getInt('v') != big.length) throw StateError('short send');
  rs.release();
  await leased.release();
  await pool.close();
  print('ok large send');

  for (final socket in sockets) {
    socket.close();
  }
  for (final file in files) {
    file.closeSync();
  }
  print('ok all');
  exit(0);
}

/// The listing itself opens a descriptor. It is dropped here by checking what
/// still exists afterwards: kept, it would hide a connection that reuses the
/// same number.
Set<int> _openDescriptors() => {
      for (final entry in Directory('/dev/fd').listSync(followLinks: false))
        if (FileSystemEntity.typeSync(entry.path, followLinks: false) !=
            FileSystemEntityType.notFound)
          int.parse(entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty)),
    };

Future<PostgresConnectionPool> _open(PostgresBinding binding, String connInfo,
    {int cache = 0}) async {
  final pool = PostgresConnectionPool.withBinding(
      binding,
      PoolConfig(
        connInfo: connInfo,
        minSize: 1,
        maxSize: 1,
        acquireTimeout: const Duration(seconds: 5),
        preservePreparedStatements: cache > 0,
        statementCacheSize: cache,
      ));
  await pool.start();
  return pool;
}

Future<void> _run(PostgresQueryExecutor exec, String sql,
    [List<Param>? params]) async {
  final rs = params == null
      ? await exec.execute(sql)
      : await exec.execute(sql, params: params);
  rs.release();
}

Future<void> _sleepParam(PostgresQueryExecutor exec, num seconds) =>
    _run(exec, r'SELECT pg_sleep($1)', [Param.float8(seconds.toDouble())]);

/// Runs a statement that makes the worker wait, one that times out, and one
/// more on the same connection.
Future<void> _path(
  PostgresBinding binding,
  String connInfo,
  String name, {
  int cache = 0,
  bool deferredBegin = false,
  required Future<void> Function(PostgresQueryExecutor exec, num seconds) run,
}) async {
  final pool = await _open(binding, connInfo, cache: cache);
  final leased = await pool.acquire();
  PostgresQueryExecutor executor(Duration timeout) =>
      PostgresQueryExecutor(binding, leased.raw,
          timeout: timeout,
          deferredBegin: deferredBegin,
          statementCache: cache > 0);
  Future<void> statement(Duration timeout, _Statement body) async {
    final exec = executor(timeout);
    try {
      await body(exec);
    } finally {
      // The fused BEGIN opened a transaction the caller ends.
      if (deferredBegin) await _run(exec, 'ROLLBACK');
    }
  }

  await statement(const Duration(seconds: 10), (e) => run(e, 0.05));
  try {
    await statement(const Duration(milliseconds: 300), (e) => run(e, 10));
    throw StateError('$name: the deadline did not fire');
  } on QueryTimeoutException {
    // Expected: cancelled and drained, the session kept.
  }
  await statement(const Duration(seconds: 10), (e) => run(e, 0.05));

  await leased.release();
  await pool.close();
  print('ok $name');
}

Future<void> _reconnect(
    PostgresBinding binding, PostgresConnectionPool pool) async {
  // One borrow each: after a loss, the lease refuses further statements.
  Future<void> borrow(String sql) async {
    final leased = await pool.acquire();
    try {
      await _run(
          PostgresQueryExecutor(binding, leased.raw,
              timeout: const Duration(seconds: 10)),
          sql);
    } finally {
      await leased.release();
    }
  }

  try {
    await borrow('SELECT pg_terminate_backend(pg_backend_pid())');
    throw StateError('reconnect: the session was not lost');
  } on ConnectionLostException {
    // Expected: the worker reconnected the slot.
  }
  await borrow('SELECT pg_sleep(0.05)');
}
