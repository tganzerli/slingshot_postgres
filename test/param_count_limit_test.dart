/// A statement with more parameters than the protocol carries is refused
/// before anything is sent, so the session and its transaction survive. Needs
/// the dev Postgres.
library;

import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

List<Param> _params(int n) => List.generate(n, (i) => Param.int4(i));

void main() {
  late PostgresConnectionPool pool;

  setUp(() async {
    pool = PostgresConnectionPool(
      PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1),
    );
    await pool.start();
  });
  tearDown(() => pool.close());

  Future<String> value(PostgresQueryExecutorContract e, String sql) async {
    final rs = await e.execute(sql);
    try {
      return rs.row(0).getString('v')!;
    } finally {
      rs.release();
    }
  }

  Future<String> pid(PostgresQueryExecutorContract e) =>
      value(e, 'SELECT pg_backend_pid()::text AS v');

  test('65535 parameters are accepted', () async {
    await withPostgresConnection(pool, (e) async {
      final rs = await e.execute(
        r'SELECT $1::int4 AS v',
        params: _params(65535),
      );
      expect(rs.row(0).getInt('v'), 0);
      rs.release();
    });
  });

  test('65536 parameters in one statement are refused', () async {
    await withPostgresConnection(pool, (e) async {
      final before = await pid(e);
      await expectLater(
        e.execute(r'SELECT $1::int4', params: _params(65536)),
        throwsArgumentError,
      );
      expect(await pid(e), before);
    });
  });

  test('in a batch nothing is sent and the transaction goes on', () async {
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    try {
      final e = uow.executor as PostgresBatchExecutor;
      // As the first statement: the deferred BEGIN has to survive the refusal.
      await expectLater(
        e.executeBatch([
          const PgBatchQuery('CREATE TEMP TABLE param_limit (id int)'),
          PgBatchQuery(r'SELECT $1::int4', _params(65536)),
        ]),
        throwsArgumentError,
      );
      await uow.executor
          .execute('CREATE TEMP TABLE param_limit (id int)')
          .then((rs) => rs.release());
      await uow.rollback();
    } finally {
      await uow.close();
    }
    await withPostgresConnection(pool, (e) async {
      expect(
        await value(
          e,
          "SELECT (to_regclass('param_limit') IS NULL)::text AS v",
        ),
        'true',
      );
    });
  });
}
