/// A server that stops answering must not hold the pool: the cancel request
/// and the `ROLLBACK` after a failed pipeline are bounded, and a session with
/// a cancel still on its way does not run the next statement.
///
/// Requires Docker Postgres (`docker/postgres/`); skipped only when the native
/// library is not built.
library;

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

import 'support/stall_proxy.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

bool _canLoadNative() {
  try {
    loadNativeDb();
    return true;
  } on StateError {
    return false;
  }
}

PostgresBinding _binding() {
  final binding = PostgresBinding(loadNativeDb());
  binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  return binding;
}

const _table = 'unreachable_server_rows';

const _inFlight = Duration(milliseconds: 300);

/// The query deadline or none, then up to 5 s for the cancel and 5 s for the
/// reconnect, plus slack.
const _bound = Duration(seconds: 15);

void main() {
  if (!_canLoadNative()) {
    test('skipped (native library not built)', () {
      markTestSkipped('libnative_db not available');
    });
    return;
  }

  late StallProxy proxy;
  late String throughProxy;

  setUp(() async {
    proxy = (await StallProxy.start(_connInfo))!;
    addTearDown(proxy.close);
    throughProxy = _connInfo
        .replaceFirst(RegExp(r'host=\S+'), 'host=127.0.0.1')
        .replaceFirst(RegExp(r'port=\S+'), 'port=${proxy.port}');
  });

  Future<PostgresConnectionPool> open(
      {int size = 1, bool deferred = false, int cache = 0}) async {
    final pool = PostgresConnectionPool.withBinding(
      _binding(),
      PoolConfig(
        connInfo: throughProxy,
        minSize: size,
        maxSize: size,
        deferSessionReset: deferred,
        preservePreparedStatements: cache > 0,
        statementCacheSize: cache,
      ),
    );
    await pool.start();
    return pool;
  }

  Future<String> value(PostgresQueryExecutor e, String sql) async {
    final rs = await e.execute(sql);
    try {
      return rs.row(0).getString('v')!;
    } finally {
      rs.release();
    }
  }

  Future<String> pid(PostgresQueryExecutor e) =>
      value(e, 'SELECT pg_backend_pid()::text AS v');

  /// The pid a new borrow finds, on a pool that must work again.
  Future<String> nextBorrow(PostgresConnectionPool pool) async {
    final leased = await pool.acquire();
    try {
      return await pid(
          PostgresQueryExecutor(pool.binding, leased.raw, lease: leased));
    } finally {
      await leased.release();
    }
  }

  /// Runs [sql] in a borrow of its own; the `v` of its first row, if any.
  Future<String?> onBorrow(PostgresConnectionPool pool, String sql) =>
      withPostgresConnection(pool, (e) async {
        final rs = await e.execute(sql);
        try {
          return rs.rowCount == 0 ? null : rs.row(0).getString('v');
        } finally {
          rs.release();
        }
      });

  group('pool_destroy', () {
    test('returns with an idle pool', () async {
      final pool = await open(size: 3);
      await proxy.mute();
      final watch = Stopwatch()..start();
      await pool.close();
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    });

    // Three queries in flight: the workers cancel side by side, so the waits
    // do not add up (one after the other would take 15 s).
    test('returns with a query in flight on every connection', () async {
      final binding = _binding();
      final pool = NativePool.create(
          binding: binding,
          conninfo: throughProxy,
          maxSize: 3,
          acquireTimeout: const Duration(seconds: 5));
      final sql = 'SELECT pg_sleep(20)'.toNativeUtf8();
      addTearDown(() => malloc.free(sql));
      for (var i = 0; i < 3; i++) {
        final port = ReceivePort();
        addTearDown(port.close);
        expect(
            binding.poolSubmitQuery(
                pool.acquire().ptr, sql, port.sendPort.nativePort, 0),
            1);
      }
      await Future<void>.delayed(_inFlight);
      await proxy.mute();
      final watch = Stopwatch()..start();
      pool.destroy();
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    });
  });

  group('query timeout', () {
    final paths = <String, (bool, int, List<Param>?, String)>{
      'simple': (false, 0, null, 'SELECT pg_sleep(10)'),
      'parameterised': (false, 0, [Param.float8(10)], r'SELECT pg_sleep($1)'),
      'prefixed by a deferred BEGIN': (
        true,
        0,
        [Param.float8(10)],
        r'SELECT pg_sleep($1)'
      ),
      'cached': (false, 16, [Param.float8(10)], r'SELECT pg_sleep($1)'),
    };
    for (final MapEntry(key: name, value: (begin, cache, params, sql))
        in paths.entries) {
      test('reports the connection lost: $name', () async {
        final pool = await open(cache: cache);
        addTearDown(pool.close);
        final before = await nextBorrow(pool);
        final leased = await pool.acquire();
        final exec = PostgresQueryExecutor(pool.binding, leased.raw,
            lease: leased,
            timeout: const Duration(seconds: 1),
            deferredBegin: begin,
            statementCache: cache > 0);
        final running = exec.execute(sql, params: params ?? const []);
        final watch = Stopwatch()..start();
        final lost =
            expectLater(running, throwsA(isA<ConnectionLostException>()));
        await Future<void>.delayed(_inFlight);
        await proxy.mute();
        await lost;
        expect(watch.elapsed, lessThan(_bound));
        await proxy.forward();
        await leased.release();
        expect(await nextBorrow(pool), isNot(before));
      });
    }
  });

  group('pipeline timeout', () {
    test('reports the connection lost', () async {
      final pool = await open();
      addTearDown(pool.close);
      final before = await nextBorrow(pool);
      final leased = await pool.acquire();
      final exec = PostgresQueryExecutor(pool.binding, leased.raw,
          lease: leased, timeout: const Duration(seconds: 1));
      final watch = Stopwatch()..start();
      final lost = expectLater(exec.executePipeline(['SELECT pg_sleep(10)']),
          throwsA(isA<ConnectionLostException>()));
      await Future<void>.delayed(_inFlight);
      await proxy.mute();
      await lost;
      expect(watch.elapsed, lessThan(_bound));
      await proxy.forward();
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
    });
  });

  group('pool_cancel', () {
    test('ends a query with no deadline while the server is silent', () async {
      final pool = await open();
      addTearDown(pool.close);
      final leased = await pool.acquire();
      final exec =
          PostgresQueryExecutor(pool.binding, leased.raw, lease: leased);
      final before = await pid(exec);
      final lost = expectLater(exec.execute('SELECT pg_sleep(30)'),
          throwsA(isA<ConnectionLostException>()));
      await Future<void>.delayed(_inFlight);
      await proxy.mute();
      final watch = Stopwatch()..start();
      pool.binding.poolCancel(leased.raw);
      expect(watch.elapsed, lessThan(const Duration(seconds: 7)));
      await lost;
      expect(watch.elapsed, lessThan(_bound));
      await proxy.forward();
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
    });

    // The query connection stays up and only the cancel request is held: the
    // statement ends normally while the cancel is still on its way.
    Future<(PooledConnection, PostgresQueryExecutor, String)> leftBehind(
        PostgresConnectionPool pool) async {
      final leased = await pool.acquire();
      final exec =
          PostgresQueryExecutor(pool.binding, leased.raw, lease: leased);
      final before = await pid(exec);
      final running = exec.execute('SELECT pg_sleep(1)');
      await Future<void>.delayed(_inFlight);
      await proxy.hold();
      pool.binding.poolCancel(leased.raw);
      (await running).release();
      await proxy.forward();
      return (leased, exec, before);
    }

    test('left behind, the next statement of the borrow does not run',
        () async {
      final pool = await open();
      addTearDown(pool.close);
      await onBorrow(pool, 'DROP TABLE IF EXISTS $_table');
      await onBorrow(pool, 'CREATE TABLE $_table (id int)');
      final (leased, exec, before) = await leftBehind(pool);
      await expectLater(exec.execute('INSERT INTO $_table VALUES (1)'),
          throwsA(isA<ConnectionLostException>()));
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
      // Time for a statement that did reach the old session to commit.
      await Future<void>.delayed(_inFlight);
      expect(
          await onBorrow(pool, 'SELECT count(*)::text AS v FROM $_table'), '0');
      await onBorrow(pool, 'DROP TABLE $_table');
    });

    test('left behind, costs nothing to the next borrow', () async {
      final pool = await open(deferred: true);
      addTearDown(pool.close);
      final (leased, _, before) = await leftBehind(pool);
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
    });
  });

  group('ROLLBACK after a failed pipeline, lost on the way', () {
    Future<(PooledConnection, PostgresQueryExecutor, String)> failPipeline(
        PostgresConnectionPool pool) async {
      final leased = await pool.acquire();
      final exec =
          PostgresQueryExecutor(pool.binding, leased.raw, lease: leased);
      final before = await pid(exec);
      await proxy.swallow('ROLLBACK');
      final watch = Stopwatch()..start();
      await expectLater(exec.executePipeline(['BEGIN', 'SELECT 1/0']),
          throwsA(isA<QueryFailedException>()));
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      return (leased, exec, before);
    }

    test('the next statement of the borrow reports the loss', () async {
      final pool = await open();
      addTearDown(pool.close);
      final (leased, exec, before) = await failPipeline(pool);
      await expectLater(
          exec.execute('SELECT 1'), throwsA(isA<ConnectionLostException>()));
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
    });

    test('released at once, costs nothing to the next borrow', () async {
      final pool = await open(deferred: true);
      addTearDown(pool.close);
      final (leased, _, before) = await failPipeline(pool);
      await leased.release();
      expect(await nextBorrow(pool), isNot(before));
    });
  });
}
