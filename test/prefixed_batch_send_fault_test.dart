/// A statement that libpq fails to send on the prefixed, the batch or the plain
/// parameterised path gives the session up: nothing of that call is committed. Needs the dev
/// Postgres and the fault build: run through tool/test_pipeline_send_fault.sh.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'prefixed_batch_send_fault';
const _failSend = ' /*fault:send*/';
const _failSync = ' /*fault:sync*/';

String _insertSql(int id) => 'INSERT INTO $_table VALUES ($id)';

PgBatchQuery _ins(int id, [String mark = '']) =>
    PgBatchQuery('${_insertSql(id)}$mark');

Future<void> _sql(PostgresQueryExecutorContract e, String s) async =>
    (await e.execute(s)).release();

/// A statement with a parameter: the Extended path, prefixed when a BEGIN or a
/// session reset is pending.
Future<void> _param(
  PostgresQueryExecutorContract e,
  int id, [
  String mark = '',
]) async =>
    (await e.execute(
      'INSERT INTO $_table VALUES (\$1)$mark',
      params: [Param.int4(id)],
    ))
        .release();

Future<void> _batch(
  PostgresQueryExecutorContract e,
  List<PgBatchQuery> queries,
) async {
  for (final rs in await (e as PostgresQueryExecutor).executeBatch(queries)) {
    rs.release();
  }
}

Future<String> _value(PostgresQueryExecutorContract e, String s) async {
  final rs = await e.execute(s);
  try {
    return rs.row(0).getString('v')!;
  } finally {
    rs.release();
  }
}

/// The runtime type of what [body] throws, or `ok`.
Future<String> _outcome(Future<void> Function() body) async {
  try {
    await body();
    return 'ok';
  } on Exception catch (e) {
    return '${e.runtimeType}';
  }
}

/// Runs [body] in a unit of work, rolled back at the end.
Future<void> _inUow(
  PostgresConnectionPool pool,
  Future<void> Function(PostgresUnitOfWork) body,
) async {
  final uow = PostgresUnitOfWork(pool);
  await uow.begin();
  try {
    await body(uow);
  } finally {
    await uow.close();
  }
}

void main() {
  if (Platform.environment['SLINGSHOT_PG_FAULT_LIB'] != '1') {
    test(
      'prefixed and batch send failure',
      () {},
      skip: 'needs tool/test_pipeline_send_fault.sh',
    );
    return;
  }

  final binding = PostgresBinding(loadNativeDb());
  binding.initDartApi(ffi.NativeApi.initializeApiDLData);

  late PostgresConnectionPool pool;
  // Reads what the server holds without touching the pool under test.
  late PostgresConnectionPool observer;

  Future<void> start(PoolConfig config) async {
    pool = PostgresConnectionPool.withBinding(binding, config);
    observer = PostgresConnectionPool.withBinding(
      binding,
      PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    );
    await pool.start();
    await observer.start();
    await withPostgresConnection(observer, (e) async {
      await _sql(e, 'DROP TABLE IF EXISTS $_table');
      await _sql(e, 'CREATE TABLE $_table (id int)');
    });
  }

  tearDown(() async {
    await pool.close();
    await observer.close();
  });

  Future<String> ids() => withPostgresConnection(
        observer,
        (e) => _value(
          e,
          "SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') "
          'AS v FROM $_table',
        ),
      );

  Future<String> pid() => withPostgresConnection(
        pool,
        (e) => _value(e, 'SELECT pg_backend_pid()::text AS v'),
      );

  /// What the pool looks like after [fail] hit a send failure.
  Future<void> check(Future<void> Function() fail) async {
    final before = await pid();
    final error = await _outcome(fail);
    final applied = await ids();
    var session = 'unusable';
    final query = await _outcome(() async {
      session = await pid() == before ? 'same' : 'new';
    });
    final next = await _outcome(
      () => withPostgresConnection(pool, (e) => _batch(e, [_ins(7)])),
    );
    expect(
      (
        error: error,
        applied: applied,
        query: query,
        session: session,
        next: next,
        rows: await ids(),
      ),
      (
        error: 'ConnectionLostException',
        applied: '',
        query: 'ok',
        session: 'new',
        next: 'ok',
        rows: '7',
      ),
    );
  }

  final manyHosts = _connInfo.replaceFirst(
    RegExp(r'host=(\S+)'),
    'host=localhost,localhost',
  );

  final configs = <String, PoolConfig>{
    'default reset': PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    'no reset': PoolConfig(
      connInfo: _connInfo,
      minSize: 1,
      maxSize: 1,
      sessionResetQuery: null,
    ),
    'several hosts': PoolConfig(connInfo: manyHosts, minSize: 1, maxSize: 1),
  };

  final batches = <String, List<PgBatchQuery>>{
    'first statement not sent': [_ins(1, _failSend), _ins(2)],
    'later statement not sent': [_ins(1), _ins(2), _ins(3, _failSend)],
    'sync not sent': [_ins(1), _ins(2, _failSync)],
  };

  for (final MapEntry(key: mode, value: config) in configs.entries) {
    group(mode, () {
      setUp(() => start(config));

      for (final MapEntry(key: name, value: queries) in batches.entries) {
        test('batch, autocommit: $name', () async {
          await check(
            () => withPostgresConnection(pool, (e) => _batch(e, queries)),
          );
        });

        test('batch, deferred BEGIN, then commit: $name', () async {
          await check(
            () => _inUow(pool, (uow) async {
              final error = await _outcome(() => _batch(uow.executor, queries));
              expect(error, 'ConnectionLostException');
              await uow.commit();
            }),
          );
        });

        test('batch, open transaction, then commit: $name', () async {
          await check(
            () => _inUow(pool, (uow) async {
              await _sql(uow.executor, _insertSql(10));
              final error = await _outcome(() => _batch(uow.executor, queries));
              expect(error, 'ConnectionLostException');
              await uow.commit();
            }),
          );
        });
      }

      // No BEGIN or reset pending: one statement, outside the pipeline.
      test('parameterised, no prefix: statement not sent', () async {
        await check(
          () => withPostgresConnection(pool, (e) => _param(e, 1, _failSend)),
        );
      });

      test('parameterised, no prefix, with a timeout', () async {
        await check(() async {
          final leased = await pool.acquire();
          try {
            final timed = PostgresQueryExecutor(
              binding,
              leased.raw,
              lease: leased,
              timeout: const Duration(seconds: 5),
            );
            await _param(timed, 1, _failSend);
          } finally {
            await leased.release();
          }
        });
      });

      test('parameterised, no prefix, in an open transaction', () async {
        await check(
          () => _inUow(pool, (uow) async {
            await _sql(uow.executor, _insertSql(10));
            final error = await _outcome(
              () => _param(uow.executor, 1, _failSend),
            );
            expect(error, 'ConnectionLostException');
            await uow.commit();
          }),
        );
      });

      test('commitWith: the COMMIT is not sent', () async {
        await check(
          () => _inUow(pool, (uow) async {
            (await uow.commitWith(_ins(1, ' /*fault:arm-commit*/'))).release();
          }),
        );
      });

      test('prefixed, deferred BEGIN: statement not sent', () async {
        await check(
          () => _inUow(pool, (uow) async {
            final error = await _outcome(
              () => _param(uow.executor, 1, _failSend),
            );
            expect(error, 'ConnectionLostException');
            await uow.commit();
          }),
        );
      });

      test('prefixed, deferred BEGIN: sync not sent', () async {
        await check(
          () => _inUow(pool, (uow) => _param(uow.executor, 1, _failSync)),
        );
      });
    });
  }

  group('deferred reset', () {
    setUp(
      () => start(
        PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          deferSessionReset: true,
        ),
      ),
    );

    // The connection is marked at release, so the next first statement carries
    // the reset.
    test('prefixed: statement not sent', () async {
      await check(
        () => withPostgresConnection(pool, (e) => _param(e, 1, _failSend)),
      );
    });

    test('prefixed with a BEGIN: statement not sent', () async {
      await check(
        () => _inUow(pool, (uow) => _param(uow.executor, 1, _failSend)),
      );
    });

    test('prefixed: a prefix in the middle of the reset not sent', () async {
      await check(() async {
        await withPostgresConnection(
          pool,
          (e) =>
              _batch(e, const [PgBatchQuery('SELECT 1 /*fault:arm-reset*/')]),
        );
        await withPostgresConnection(pool, (e) => _param(e, 1));
      });
    });

    test('batch: later statement not sent', () async {
      await check(
        () => withPostgresConnection(
          pool,
          (e) => _batch(e, [_ins(1), _ins(2, _failSend)]),
        ),
      );
    });
  });

  // With the cache on, statements are prepared under a name, and so are the
  // reset's prefixes.
  for (final deferred in [false, true]) {
    group('statement cache, deferred reset $deferred', () {
      Future<void> startCached(int capacity) => start(
            PoolConfig(
              connInfo: _connInfo,
              minSize: 1,
              maxSize: 1,
              statementCacheSize: capacity,
              preservePreparedStatements: true,
              deferSessionReset: deferred,
            ),
          );

      Future<void> run(List<String> sql) => withPostgresConnection(
            pool,
            (e) => _batch(e, [for (final s in sql) PgBatchQuery(s)]),
          );

      test('a Prepare is not sent', () async {
        await startCached(16);
        await check(
          () => withPostgresConnection(
            pool,
            (e) => _batch(e, [_ins(1), _ins(2, _failSend)]),
          ),
        );
      });

      test('a prepared execution is not sent', () async {
        await startCached(16);
        await check(() async {
          await run(['SELECT 1 /*fault:arm-exec*/']);
          // In a lease of its own: a reset prefix sent by name counts too.
          await withPostgresConnection(
            pool,
            (e) => _batch(e, [_ins(1), _ins(2)]),
          );
        });
      });

      test('a Close is not sent, another already queued', () async {
        await startCached(2);
        await check(() async {
          await run(['SELECT 1', 'SELECT 2']);
          await run(['SELECT 3', 'SELECT 4 /*fault:arm-close*/']);
          await run([_insertSql(1)]);
        });
      });

      // The server lost the cached statement, so the batch runs again; the
      // second Prepare is the one that fails.
      test('the retry of a stale statement fails to send', () async {
        await startCached(16);
        final select = 'SELECT count(*) FROM $_table /*fault:reprepare*/';
        await check(() async {
          await run([select]);
          await withPostgresConnection(pool, (e) => _sql(e, 'DEALLOCATE ALL'));
          await run([select]);
        });
      });
    });
  }
}
