/// SQLSTATE and constraint name of a server error, on every execution path,
/// and the exported type of a failed pool start. Requires the dev Postgres.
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

const _table = 'server_error_fields';
const _pkey = '${_table}_pkey';
const _deferred = '${_table}_v_key';
const _dup = 'INSERT INTO $_table VALUES (1, 100)';

Matcher _serverError(String sqlState, [String? constraint]) =>
    throwsA(isA<PostgresQueryFailedException>()
        .having((e) => e.sqlState, 'sqlState', sqlState)
        .having((e) => e.constraintName, 'constraintName', constraint)
        .having((e) => e.code, 'code', isNull));

final _unique = _serverError('23505', _pkey);

Future<void> _sql(PostgresQueryExecutorContract e, String s,
        [List<Param> params = const []]) async =>
    (await e.execute(s, params: params)).release();

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  final configs = <String, PoolConfig>{
    'default reset': PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    'statement cache': PoolConfig(
        connInfo: _connInfo,
        minSize: 1,
        maxSize: 1,
        statementCacheSize: 16,
        preservePreparedStatements: true),
  };

  for (final MapEntry(key: mode, value: config) in configs.entries) {
    group(mode, () {
      late PostgresConnectionPool pool;
      var skip = binding == null;

      setUpAll(() async {
        if (skip) return;
        pool = PostgresConnectionPool.withBinding(binding!, config);
        try {
          await pool.start();
        } on NativePoolStartupException {
          skip = true;
          return;
        }
        await withPostgresConnection(pool, (e) async {
          await _sql(e, 'DROP TABLE IF EXISTS $_table');
          await _sql(
              e,
              'CREATE TABLE $_table (id int PRIMARY KEY, v int, '
              'CONSTRAINT $_deferred UNIQUE (v) DEFERRABLE INITIALLY DEFERRED)');
          await _sql(e, _dup);
        });
      });

      tearDownAll(() async {
        if (skip) return;
        await withPostgresConnection(
            pool, (e) => _sql(e, 'DROP TABLE IF EXISTS $_table'));
        await pool.close();
      });

      void dbTest(
          String name, Future<void> Function(PostgresQueryExecutor e) body) {
        test(name, () async {
          if (skip) return markTestSkipped('no Postgres or native library');
          await withPostgresConnection(
              pool, (e) => body(e as PostgresQueryExecutor));
        });
      }

      dbTest('simple query', (e) async {
        await expectLater(_sql(e, _dup), _unique);
      });

      dbTest('parameterised query', (e) async {
        await expectLater(
            _sql(e, r'INSERT INTO server_error_fields VALUES ($1)',
                [Param.int4(1)]),
            _unique);
      });

      dbTest('no constraint involved', (e) async {
        await expectLater(_sql(e, 'SELECT 1/0'), _serverError('22012'));
        await expectLater(_sql(e, r'SELECT 1/$1::int', [Param.int4(0)]),
            _serverError('22012'));
      });

      dbTest('later statement of a multi-statement string', (e) async {
        await expectLater(_sql(e, 'SELECT 1; $_dup'), _unique);
      });

      dbTest('multi-read', (e) async {
        await expectLater(e.executeMultiRead(['SELECT 1', _dup]), _unique);
      });

      dbTest('batch', (e) async {
        await expectLater(
            e.executeBatch(
                const [PgBatchQuery('SELECT 1'), PgBatchQuery(_dup)]),
            throwsA(isA<PgBatchQueryFailedException>()
                .having((x) => x.index, 'index', 1)
                .having((x) => x.sqlState, 'sqlState', '23505')
                .having((x) => x.constraintName, 'constraintName', _pkey)));
      });

      dbTest('batch run one statement at a time', (e) async {
        PostgresQueryExecutor.debugForceSequentialBatch = true;
        addTearDown(
            () => PostgresQueryExecutor.debugForceSequentialBatch = false);
        await expectLater(
            e.executeBatch(
                const [PgBatchQuery('SELECT 1'), PgBatchQuery(_dup)]),
            throwsA(isA<PgBatchQueryFailedException>()
                .having((x) => x.sqlState, 'sqlState', '23505')
                .having((x) => x.constraintName, 'constraintName', _pkey)));
      });

      dbTest('batch and pipeline messages keep the SQLSTATE suffix', (e) async {
        final suffixed = throwsA(isA<QueryFailedException>().having(
            (x) => x.serverMessage,
            'serverMessage',
            endsWith('[SQLSTATE 23505]')));
        await expectLater(e.executeBatch(const [PgBatchQuery(_dup)]), suffixed);
        await expectLater(e.executePipeline([_dup]), suffixed);
      });

      dbTest('pipeline', (e) async {
        await expectLater(e.executePipeline(['SELECT 1', _dup]), _unique);
      });

      dbTest('the message is unchanged', (e) async {
        await expectLater(
            _sql(e, _dup),
            throwsA(isA<QueryFailedException>()
                .having((x) => '$x', 'toString',
                    startsWith('QueryFailedException(ERROR:'))
                .having((x) => x.serverMessage, 'serverMessage',
                    isNot(contains('SQLSTATE')))));
      });

      test('deferred constraint, raised by the COMMIT', () async {
        if (skip) return markTestSkipped('no Postgres or native library');
        await expectLater(
            withTransaction(
                pool, (e) => _sql(e, 'INSERT INTO $_table VALUES (2, 100)')),
            _serverError('23505', _deferred));
      });

      test('deferred constraint, raised by commitWith', () async {
        if (skip) return markTestSkipped('no Postgres or native library');
        final uow = PostgresUnitOfWork(pool);
        await uow.begin();
        await expectLater(
            uow.commitWith(
                const PgBatchQuery('INSERT INTO $_table VALUES (3, 100)')),
            throwsA(isA<PostgresCommitFailedException>().having(
                (x) => x.cause,
                'cause',
                isA<PostgresQueryFailedException>()
                    .having((c) => c.sqlState, 'sqlState', '23505')
                    .having((c) => c.constraintName, 'constraintName',
                        _deferred))));
        await uow.close();
      });
    });
  }

  test('a failed start is catchable by type from the barrel', () async {
    if (binding == null) return markTestSkipped('no native library');
    final pool = PostgresConnectionPool.withBinding(
        binding,
        const PoolConfig(
            connInfo: 'host=127.0.0.1 port=1 dbname=x user=x connect_timeout=2',
            minSize: 1,
            maxSize: 1));
    await expectLater(pool.start(), throwsA(isA<NativePoolStartupException>()));
    await pool.close();
  });
}
