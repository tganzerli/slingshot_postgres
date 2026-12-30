/// `timeout` on the public entry points: `withTransaction`,
/// `withPostgresConnection` and `PostgresUnitOfWork`. Requires the dev
/// Postgres; skips if the native lib or the server is missing.
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

import 'support/stall_proxy.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _short = Duration(milliseconds: 300);
const _table = 'query_timeout_t';
const _slow = 'SELECT pg_sleep(10)';

final _timedOut = throwsA(
    isA<QueryTimeoutException>().having((e) => e.timeout, 'timeout', _short));

typedef _Exec = PostgresQueryExecutorContract;

Future<String?> _one(_Exec e, String sql) async {
  final rs = await e.execute(sql);
  final value = rs.rowCount == 0 ? null : '${rs.row(0).toMap().values.first}';
  rs.release();
  return value;
}

Future<String?> _pid(PostgresConnectionPool pool) =>
    withPostgresConnection(pool, (e) => _one(e, 'SELECT pg_backend_pid()'));

Future<String?> _count(PostgresConnectionPool pool) => withPostgresConnection(
    pool, (e) => _one(e, 'SELECT count(*) FROM $_table'));

/// Every way a statement can be sent through an executor.
final _paths = <String, Future<void> Function(_Exec)>{
  'simple': (e) async => e.execute(_slow),
  'extended': (e) async => e.execute(r'SELECT pg_sleep($1)', params: [
        Param.int4(10),
      ]),
  'multi-read': (e) async => (e as dynamic).executeMultiRead([_slow]),
  'pipeline': (e) async => (e as dynamic).executePipeline([_slow]),
  'batch': (e) async =>
      (e as PostgresBatchExecutor).executeBatch(const [PgBatchQuery(_slow)]),
};

void main() {
  Future<PostgresConnectionPool?> open(
      {int cache = 0, bool deferReset = false, String? connInfo}) async {
    final pool = PostgresConnectionPool(PoolConfig(
      connInfo: connInfo ?? _connInfo,
      minSize: 1,
      maxSize: 1,
      preservePreparedStatements: cache > 0,
      statementCacheSize: cache,
      deferSessionReset: deferReset,
    ));
    try {
      await pool.start();
    } on Object catch (e) {
      markTestSkipped('native library or Postgres unavailable: $e');
      return null;
    }
    addTearDown(pool.close);
    return pool;
  }

  setUpAll(() async {
    final pool = PostgresConnectionPool(
        PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
    try {
      await pool.start();
    } on Object {
      return;
    }
    await withPostgresConnection(pool, (e) async {
      await e.execute('DROP TABLE IF EXISTS $_table');
      await e.execute('CREATE TABLE $_table (id int)');
      await e.execute('CREATE OR REPLACE FUNCTION query_timeout_slow() '
          'RETURNS trigger LANGUAGE plpgsql AS '
          r'$$ BEGIN PERFORM pg_sleep(10); RETURN NULL; END $$');
    });
    await pool.close();
  });

  tearDown(() async {
    final pool = PostgresConnectionPool(
        PoolConfig(connInfo: _connInfo, minSize: 1, maxSize: 1));
    try {
      await pool.start();
    } on Object {
      return;
    }
    await withPostgresConnection(pool, (e) => e.execute('TRUNCATE $_table'));
    await pool.close();
  });

  for (final cache in [0, 8]) {
    group('statement cache $cache', () {
      for (final MapEntry(key: name, value: run) in _paths.entries) {
        test('withPostgresConnection, $name', () async {
          final pool = await open(cache: cache);
          if (pool == null) return;
          final pid = await _pid(pool);
          final watch = Stopwatch()..start();
          await expectLater(
              withPostgresConnection(pool, run, timeout: _short), _timedOut);
          expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
          expect(await _pid(pool), pid);
        });

        // First statement: the deferred BEGIN rides with it.
        for (final first in [true, false]) {
          test('withTransaction, $name, ${first ? 'first' : 'later'}',
              () async {
            final pool = await open(cache: cache);
            if (pool == null) return;
            final pid = await _pid(pool);
            await expectLater(
                withTransaction(pool, (tx) async {
                  if (!first) {
                    await tx.execute('INSERT INTO $_table VALUES (1)');
                  }
                  await run(tx);
                }, timeout: _short),
                _timedOut);
            expect(await _pid(pool), pid);
            expect(await _count(pool), '0');
          });
        }
      }

      test('commitWith', () async {
        final pool = await open(cache: cache);
        if (pool == null) return;
        final uow = PostgresUnitOfWork(pool, timeout: _short);
        await uow.begin();
        await expectLater(uow.commitWith(const PgBatchQuery(_slow)), _timedOut);
        expect(await _count(pool), '0');
      });
    });
  }

  test('COMMIT runs under the deadline and nothing is applied', () async {
    final pool = await open();
    if (pool == null) return;
    await withPostgresConnection(
        pool,
        (e) => e.execute('CREATE CONSTRAINT TRIGGER query_timeout_commit '
            'AFTER INSERT ON $_table DEFERRABLE INITIALLY DEFERRED '
            'FOR EACH ROW EXECUTE FUNCTION query_timeout_slow()'));
    addTearDown(() => withPostgresConnection(
        pool,
        (e) => e.execute(
            'DROP TRIGGER IF EXISTS query_timeout_commit ON $_table')));
    final pid = await _pid(pool);
    await expectLater(
        withTransaction(
            pool, (tx) => tx.execute('INSERT INTO $_table VALUES (1)'),
            timeout: _short),
        _timedOut);
    expect(await _pid(pool), pid);
    expect(await _count(pool), '0');
  });

  test('a caught timeout leaves the transaction aborted', () async {
    final pool = await open();
    if (pool == null) return;
    await withTransaction(pool, (tx) async {
      await tx.execute('INSERT INTO $_table VALUES (1)');
      await expectLater(tx.execute(_slow), _timedOut);
      await expectLater(
          tx.execute('SELECT 1'), throwsA(isA<PostgresQueryFailedException>()));
    }, timeout: _short);
    expect(await _count(pool), '0');
  });

  test('savepoint recovers from a timeout', () async {
    final pool = await open();
    if (pool == null) return;
    final uow = PostgresUnitOfWork(pool, timeout: _short);
    await uow.begin();
    await uow.executor.execute('INSERT INTO $_table VALUES (1)');
    await expectLater(
        uow.savepoint(() => uow.executor.execute(_slow)), _timedOut);
    await uow.executor.execute('INSERT INTO $_table VALUES (2)');
    await uow.commit();
    expect(await _count(pool), '2');
  });

  // A deadline can cancel the request before its BEGIN ran. That cannot be
  // timed from outside, so the first statement ends the transaction itself:
  // the connection is left idle, as then.
  for (final binary in [false, true]) {
    test(
        'a BEGIN lost to an aborted dispatch is sent again '
        '(${binary ? 'batch' : 'simple'})', () async {
      final pool = await open();
      if (pool == null) return;
      final uow = PostgresUnitOfWork(pool, timeout: _short);
      await uow.begin();
      if (binary) {
        await expectLater(
            (uow.executor as PostgresBatchExecutor).executeBatch(
                const [PgBatchQuery('COMMIT'), PgBatchQuery(_slow)]),
            _timedOut);
      } else {
        await expectLater(uow.executor.execute('COMMIT; $_slow'), _timedOut);
      }
      await uow.executor.execute('INSERT INTO $_table VALUES (1)');
      await uow.rollback();
      expect(await _count(pool), '0');
    });
  }

  test('with a deferred session reset pending', () async {
    final pool = await open(deferReset: true);
    if (pool == null) return;
    await withPostgresConnection(
        pool, (e) => e.execute("SET application_name = 'previous'"));
    await withPostgresConnection(pool, (e) async {
      await expectLater(e.execute(_slow), _timedOut);
      expect(await _one(e, 'SHOW application_name'), isNot('previous'));
    }, timeout: _short);
  });

  // The reset rides the first statement: a caught timeout there must leave
  // the transaction aborted all the same.
  for (final MapEntry(key: name, value: run) in _paths.entries) {
    test('first statement with a deferred reset pending, $name', () async {
      final pool = await open(deferReset: true);
      if (pool == null) return;
      await withPostgresConnection(pool, (e) => e.execute('SELECT 1'));
      await withTransaction(pool, (tx) async {
        await expectLater(run(tx), _timedOut);
        await expectLater(
            tx.execute('INSERT INTO $_table VALUES (1)'),
            throwsA(isA<PostgresQueryFailedException>()
                .having((e) => e.sqlState, 'sqlState', '25P02')));
      }, timeout: _short);
      expect(await _count(pool), '0');
    });
  }

  // The proxy holds the RELEASE back past the deadline, then lets it through:
  // the savepoint is gone on the server, so the scope cannot be undone.
  test('a timeout on RELEASE SAVEPOINT leaves nothing to commit', () async {
    final proxy = await StallProxy.start(_connInfo);
    if (proxy == null) {
      markTestSkipped('the conninfo cannot be proxied');
      return;
    }
    addTearDown(proxy.close);
    final pool = await open(
        connInfo: '$_connInfo host=127.0.0.1 port=${proxy.port} '
            'sslmode=disable');
    if (pool == null) return;
    final uow = PostgresUnitOfWork(pool, timeout: _short);
    await uow.begin();
    await expectLater(uow.savepoint(() async {
      await uow.executor.execute('INSERT INTO $_table VALUES (1)');
      await proxy.stall();
      Timer(const Duration(milliseconds: 900), proxy.resume);
    }), _timedOut);
    await expectLater(uow.commit(), throwsA(isA<TransactionStateError>()));
    expect(await _count(pool), '0');
  });

  // The proxy holds the statement back past the deadline, so the cancel finds
  // nothing to cancel and the server then runs it.
  for (final deferReset in [false, true]) {
    for (final first in [true, false]) {
      test(
          'a cancel that misses still aborts the transaction '
          '(${first ? 'first' : 'later'} statement'
          '${deferReset ? ', deferred reset' : ''})', () async {
        final proxy = await StallProxy.start(_connInfo);
        if (proxy == null) {
          markTestSkipped('the conninfo cannot be proxied');
          return;
        }
        addTearDown(proxy.close);
        final pool = await open(
            deferReset: deferReset,
            connInfo: '$_connInfo host=127.0.0.1 port=${proxy.port} '
                'sslmode=disable');
        if (pool == null) return;
        await withPostgresConnection(pool, (e) => e.execute('SELECT 1'));
        await withTransaction(pool, (tx) async {
          if (!first) {
            await tx.execute('INSERT INTO $_table VALUES (1)');
          }
          await proxy.stall();
          Timer(const Duration(milliseconds: 900), proxy.resume);
          await expectLater(
              tx.execute('INSERT INTO $_table VALUES (2)'), _timedOut);
          await expectLater(
              tx.execute('INSERT INTO $_table VALUES (3)'),
              throwsA(isA<PostgresQueryFailedException>()
                  .having((e) => e.sqlState, 'sqlState', '25P02')));
        }, timeout: _short);
        expect(await _count(pool), '0');
      });
    }
  }

  // Another session locks a temp table of the pool's session, so that the
  // reset sent on its own, ahead of a pipeline, times out inside its BEGIN.
  // The transaction of the unit of work is still to be opened.
  test('a timeout in the reset keeps the BEGIN that was not sent', () async {
    final pool = await open(cache: 8, deferReset: true);
    final other = await open();
    if (pool == null || other == null) return;
    var schema = '';
    await withPostgresConnection(pool, (e) async {
      await e.execute('CREATE TEMP TABLE query_timeout_tmp (id int)');
      schema = (await _one(
          e,
          'SELECT nspname FROM pg_namespace '
          'WHERE oid = pg_my_temp_schema()'))!;
    });
    final locker = PostgresUnitOfWork(other);
    await locker.begin();
    await locker.executor
        .execute('LOCK TABLE $schema.query_timeout_tmp IN ACCESS SHARE MODE');

    final uow = PostgresUnitOfWork(pool, timeout: _short);
    await uow.begin();
    await expectLater(_paths['pipeline']!(uow.executor), _timedOut);
    await locker.rollback();
    await uow.executor.execute('INSERT INTO $_table VALUES (1)');
    await uow.rollback();
    expect(await _count(other), '0');
  });

  test('a server that stops answering ends in ConnectionLostException',
      () async {
    final proxy = await StallProxy.start(_connInfo);
    if (proxy == null) {
      markTestSkipped('the conninfo cannot be proxied');
      return;
    }
    addTearDown(proxy.close);
    final pool = await open(
        connInfo: '$_connInfo host=127.0.0.1 port=${proxy.port} '
            'sslmode=disable connect_timeout=2');
    if (pool == null) return;
    final uow = PostgresUnitOfWork(pool, timeout: _short);
    await uow.begin();
    await uow.executor.execute('INSERT INTO $_table VALUES (1)');
    await proxy.mute();
    final watch = Stopwatch()..start();
    await expectLater(uow.executor.execute('SELECT 1'),
        throwsA(isA<ConnectionLostException>()));
    await uow.close();
    expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
    await proxy.forward();
    // Lets the abandoned session see its client gone and drop its locks.
    await proxy.resume();
    expect(await withPostgresConnection(pool, (e) => _one(e, 'SELECT 1')), '1');
  });

  test('a fraction of a millisecond is a deadline, not "none"', () async {
    final pool = await open();
    if (pool == null) return;
    await expectLater(
        withPostgresConnection(pool, (e) => e.execute(_slow),
            timeout: const Duration(microseconds: 10)),
        throwsA(isA<QueryTimeoutException>()));
  });

  test('zero and negative are refused before anything is acquired', () async {
    final pool = await open();
    if (pool == null) return;
    for (final t in [Duration.zero, const Duration(seconds: -1)]) {
      await expectLater(withPostgresConnection(pool, (e) async {}, timeout: t),
          throwsArgumentError);
      await expectLater(
          withTransaction(pool, (e) async {}, timeout: t), throwsArgumentError);
      expect(() => PostgresUnitOfWork(pool, timeout: t), throwsArgumentError);
    }
    expect(pool.borrowed, 0);
  });
}
