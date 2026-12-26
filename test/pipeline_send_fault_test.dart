/// A pipeline statement that libpq fails to send gives the session up: nothing
/// of that call is left queued to run later. Needs the dev Postgres and the
/// fault build: run through tool/test_pipeline_send_fault.sh.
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

const _table = 'pipeline_send_fault';
const _failSend = ' /*fault:send*/';
const _failSync = ' /*fault:sync*/';

String _insert(int id) => 'INSERT INTO $_table VALUES ($id)';

Future<void> _sql(PostgresQueryExecutorContract e, String s) async =>
    (await e.execute(s)).release();

Future<void> _pipe(PostgresQueryExecutorContract e, List<String> q) =>
    (e as PostgresQueryExecutor).executePipeline(q);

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

void main() {
  if (Platform.environment['SLINGSHOT_PG_FAULT_LIB'] != '1') {
    test(
      'pipeline send failure',
      () {},
      skip: 'needs tool/test_pipeline_send_fault.sh',
    );
    return;
  }

  final binding = PostgresBinding(loadNativeDb());
  binding.initDartApi(ffi.NativeApi.initializeApiDLData);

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

  for (final MapEntry(key: mode, value: config) in configs.entries) {
    group(mode, () {
      late PostgresConnectionPool pool;
      // Reads what the server holds without touching the pool under test.
      late PostgresConnectionPool observer;

      setUp(() async {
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
      });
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
          () => withPostgresConnection(pool, (e) => _pipe(e, [_insert(7)])),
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

      // The caller's own COMMIT may already be queued when the Sync fails,
      // and closing the old connection sends what is buffered: the outcome is
      // unknown, as for any lost connection.
      test('a queued COMMIT: all or nothing, and the pool recovers', () async {
        final error = await _outcome(() => withPipelinedTransaction(
            pool, [_insert(1), _insert(2) + _failSync]));
        expect(error, 'ConnectionLostException');
        expect(await ids(), anyOf('', '1,2'));
        await withPostgresConnection(pool, (e) => _pipe(e, [_insert(7)]));
        expect(await ids(), endsWith('7'));
      });

      final cases = <String, List<String>>{
        'first statement not sent': [_insert(1) + _failSend, _insert(2)],
        'later statement not sent': [_insert(1), _insert(2) + _failSend],
        'sync not sent': [_insert(1), _insert(2) + _failSync],
      };

      for (final MapEntry(key: name, value: queries) in cases.entries) {
        test('autocommit: $name', () async {
          await check(
            () => withPostgresConnection(pool, (e) => _pipe(e, queries)),
          );
        });

        test('in a transaction: $name', () async {
          await check(() async {
            final uow = PostgresUnitOfWork(pool);
            await uow.begin();
            try {
              await _sql(uow.executor, _insert(10));
              await _pipe(uow.executor, queries);
            } finally {
              await uow.rollback();
              await uow.close();
            }
          });
        });
      }
    });
  }
}
