/// Integration tests for `PostgresUnitOfWork.commitWith`: the last statement
/// and the `COMMIT` in one batch (one Sync, one round-trip), with the rows of
/// the statement back and each failure reported as its own exception.
///
/// Every case runs with the statement cache off and on, and with the
/// default session reset and with `sessionResetQuery: null`, each in the
/// batched path and in the sequential fallback (older native library).
/// Requires the dev Postgres; skips if the native lib or the server is
/// missing.
library;

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:slingshot_postgres/src/postgres/postgres_query_executor.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'k115_commit_with';

const _kill = 'SELECT pg_terminate_backend(pg_backend_pid())';

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }
  if (binding == null || binding.poolSubmitBatch == null) {
    test('skipped (native library not built or older than MINOR 8)', () {
      markTestSkipped('libnative_db with ABI MINOR 8 not available');
    });
    return;
  }
  final b = binding;

  test('commitWith without begin() throws before touching the database',
      () async {
    final pool = PostgresConnectionPool.withBinding(
        b, PoolConfig(connInfo: _connInfo, minSize: 0, maxSize: 1));
    await expectLater(
      PostgresUnitOfWork(pool).commitWith(const PgBatchQuery('SELECT 1')),
      throwsA(isA<TransactionStateError>()),
    );
  });

  for (final cache in [0, 8]) {
    for (final resetOff in [false, true]) {
      for (final sequential in [false, true]) {
        final name = 'cache=$cache, reset=${resetOff ? 'null' : 'default'}, '
            '${sequential ? 'sequential fallback' : 'batched'}';
        group(name, () {
          _cases(b, cache: cache, resetOff: resetOff, sequential: sequential);
        });
      }
    }
  }
}

void _cases(PostgresBinding b,
    {required int cache, required bool resetOff, required bool sequential}) {
  late PostgresConnectionPool pool;
  var skip = false;

  setUp(() async {
    PostgresQueryExecutor.debugForceSequentialBatch = sequential;
    pool = PostgresConnectionPool.withBinding(
        b,
        resetOff
            ? PoolConfig(
                connInfo: _connInfo,
                minSize: 1,
                maxSize: 2,
                acquireTimeout: const Duration(seconds: 3),
                sessionResetQuery: null,
                statementCacheSize: cache)
            : PoolConfig(
                connInfo: _connInfo,
                minSize: 1,
                maxSize: 2,
                acquireTimeout: const Duration(seconds: 3),
                preservePreparedStatements: true,
                statementCacheSize: cache));
    try {
      await pool.start();
    } on NativePoolStartupException {
      skip = true;
      return;
    }
    await withPostgresConnection(pool, (exec) async {
      (await exec.execute('DROP TABLE IF EXISTS $_table')).release();
      (await exec.execute('CREATE TABLE $_table ('
              'id int PRIMARY KEY, v text, '
              'u int UNIQUE DEFERRABLE INITIALLY DEFERRED)'))
          .release();
    });
  });

  tearDown(() async {
    PostgresQueryExecutor.debugForceSequentialBatch = false;
    if (skip) return;
    await withPostgresConnection(pool, (exec) async {
      (await exec.execute('DROP TABLE IF EXISTS $_table')).release();
    });
    await pool.close();
  });

  bool skipped() {
    if (skip) {
      markTestSkipped(
          'Postgres not reachable — start PostgreSQL at localhost:5432');
    }
    return skip;
  }

  PgBatchQuery insert(int id, String v, int u, {bool returning = false}) =>
      PgBatchQuery(
          'INSERT INTO $_table VALUES (\$1, \$2, \$3)'
          '${returning ? ' RETURNING v' : ''}',
          [Param.int4(id), Param.text(v), Param.int4(u)]);

  Future<void> run(PostgresQueryExecutorContract exec, PgBatchQuery q) async =>
      (await exec.execute(q.sql, params: q.params)).release();

  Future<int> rows() => withPostgresConnection(pool, (exec) async {
        final rs = await exec.execute('SELECT count(*)::int AS n FROM $_table');
        try {
          return rs.row(0).getInt('n')!;
        } finally {
          rs.release();
        }
      });

  // A connection that inherited an open or failed transaction would fail
  // this (25P02) or see a transaction start older than the statement.
  Future<bool> nextBorrowIsClean() =>
      withPostgresConnection(pool, (exec) async {
        final rs = await exec
            .execute('SELECT (now() = statement_timestamp())::text AS v');
        try {
          return rs.row(0).getString('v') == 'true';
        } finally {
          rs.release();
        }
      });

  test('success: returns the rows, ends the unit, persists', () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    final rs = await uow.commitWith(insert(2, 'b', 2, returning: true));
    try {
      expect(rs.rowCount, 1);
      expect(rs.row(0).getString('v'), 'b');
    } finally {
      rs.release();
    }
    expect(uow.isActive, isFalse);
    await uow.close(); // no-op on an ended unit
    expect(() => uow.commit(), throwsA(isA<TransactionStateError>()));
    expect(await rows(), 2);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('round-trips: ${sequential ? 'two' : 'one'} for statement + COMMIT',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    final before = PostgresQueryExecutor.debugNativeSubmits;
    final rs = await uow.commitWith(insert(2, 'b', 2));
    final cost = PostgresQueryExecutor.debugNativeSubmits - before;
    rs.release();
    // The release of a connection outside a transaction sends nothing with
    // the reset off; the default reset costs one more round-trip of its
    // own, on release, whatever ended the transaction.
    final releaseCost = resetOff ? 0 : 1;
    expect(cost, (sequential ? 2 : 1) + releaseCost);
  });

  test('releases the row lock taken in the transaction', () async {
    if (skipped()) return;
    await withPostgresConnection(pool, (exec) => run(exec, insert(1, 'a', 1)));
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    (await uow.executor.execute(
            'SELECT v FROM $_table WHERE id = \$1 FOR UPDATE',
            params: [Param.int4(1)]))
        .release();
    (await uow.commitWith(PgBatchQuery(
            'UPDATE $_table SET v = \$1 WHERE id = \$2',
            [Param.text('z'), Param.int4(1)])))
        .release();
    final v = await withPostgresConnection(pool, (exec) async {
      final rs = await exec
          .execute('SELECT v FROM $_table WHERE id = 1 FOR UPDATE NOWAIT');
      try {
        return rs.row(0).getString('v');
      } finally {
        rs.release();
      }
    });
    expect(v, 'z');
  });

  test('statement fails: its error, rolled back, unit ended, clean connection',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    await expectLater(
      uow.commitWith(PgBatchQuery(r'SELECT 1 / $1 AS v', [Param.int4(0)])),
      throwsA(isA<QueryFailedException>().having(
          (e) => e.serverMessage,
          'serverMessage',
          // The SQLSTATE is appended by the batch path only; the sequential
          // fallback reports what `execute` reports.
          allOf(contains('division by zero'),
              sequential ? anything : contains('22012')))),
    );
    expect(uow.isActive, isFalse);
    expect(() => uow.commit(), throwsA(isA<TransactionStateError>()));
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('COMMIT fails: PostgresCommitFailedException, nothing committed',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 7));
    // Same `u`: the deferred UNIQUE fires at COMMIT, not at the INSERT.
    await expectLater(
      uow.commitWith(insert(2, 'b', 7)),
      throwsA(isA<PostgresCommitFailedException>().having(
          (e) => e.cause.serverMessage,
          'cause',
          allOf(contains('duplicate key'),
              sequential ? anything : contains('23505')))),
    );
    expect(uow.isActive, isFalse);
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('as the first statement: the deferred BEGIN rides the same batch',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    final rs = await uow.commitWith(insert(1, 'a', 1, returning: true));
    try {
      expect(rs.row(0).getString('v'), 'a');
    } finally {
      rs.release();
    }
    expect(await rows(), 1);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('commitWithLeading: leading statements ride the same batch', () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    final before = PostgresQueryExecutor.debugNativeSubmits;
    final rs = await uow.commitWithLeading(
        [insert(1, 'a', 1), insert(2, 'b', 2)],
        insert(3, 'c', 3, returning: true));
    final cost = PostgresQueryExecutor.debugNativeSubmits - before;
    try {
      expect(rs.rowCount, 1);
      expect(rs.row(0).getString('v'), 'c');
    } finally {
      rs.release();
    }
    expect(uow.isActive, isFalse);
    // BEGIN + 2 leading + last + COMMIT: one round-trip batched; in series
    // the deferred BEGIN rides the first statement, so four. Plus the
    // release reset when it is on.
    expect(cost, (sequential ? 4 : 1) + (resetOff ? 0 : 1));
    expect(await rows(), 3);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('commitWithLeading: a leading statement fails — its index, rolled back',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await expectLater(
      uow.commitWithLeading([
        PgBatchQuery(r'SELECT ($1::int4 / 0)::text', [Param.int4(1)]),
        insert(1, 'a', 1),
      ], insert(2, 'b', 2)),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index', 0)),
    );
    expect(uow.isActive, isFalse);
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('commitWithLeading: last fails — index leading.length, rolled back',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await expectLater(
      uow.commitWithLeading([insert(1, 'a', 1)], insert(1, 'dup', 2)),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index', 1)
          .having(
              (e) => e.serverMessage, 'message', contains('duplicate key'))),
    );
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('commitWithLeading: COMMIT fails — PostgresCommitFailedException',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await expectLater(
      uow.commitWithLeading([insert(1, 'a', 7)], insert(2, 'b', 7)),
      throwsA(isA<PostgresCommitFailedException>()),
    );
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('commitWithLeading with no leading statements is commitWith', () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    (await uow.commitWithLeading(const [], insert(1, 'a', 1))).release();
    expect(await rows(), 1);
  });

  test('commitWith: a failing statement is a PgBatchQueryFailedException 0',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    await expectLater(
      uow.commitWith(insert(1, 'dup', 2)),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index', 0)),
    );
  });

  test('after success: commit, rollback and close send nothing', () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    (await uow.commitWith(insert(1, 'a', 1))).release();
    final before = PostgresQueryExecutor.debugNativeSubmits;
    await expectLater(uow.commit(), throwsA(isA<TransactionStateError>()));
    await expectLater(uow.rollback(), throwsA(isA<TransactionStateError>()));
    await expectLater(uow.commitWith(insert(2, 'b', 2)),
        throwsA(isA<TransactionStateError>()));
    await uow.close();
    expect(PostgresQueryExecutor.debugNativeSubmits - before, 0);
    expect(await rows(), 1);
  });

  test('binaryResult: rows come back in binary format', () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    final rs = await uow.commitWith(
        PgBatchQuery('INSERT INTO $_table VALUES (\$1, \$2, \$3) RETURNING id',
            [Param.int4(41), Param.text('a'), Param.int4(1)]),
        binaryResult: true);
    try {
      expect(rs.row(0).getInt('id'), 41);
    } finally {
      rs.release();
    }
    expect(await rows(), 1);
  });

  test('connection already lost: ConnectionLostException, nothing sent',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    await expectLater(
        uow.executor.execute(_kill), throwsA(isA<ConnectionLostException>()));
    final before = PostgresQueryExecutor.debugNativeSubmits;
    await expectLater(
      uow.commitWith(insert(2, 'b', 2)),
      throwsA(
          isA<ConnectionLostException>().having((e) => e.sql, 'sql', 'COMMIT')),
    );
    // Nothing goes to the dead session; only the release of the (reconnected)
    // slot runs the default reset, as after any other end.
    expect(PostgresQueryExecutor.debugNativeSubmits - before, resetOff ? 0 : 1);
    expect(uow.isActive, isFalse);
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });

  test('connection lost during the batch: unit ended, nothing committed',
      () async {
    if (skipped()) return;
    final uow = PostgresUnitOfWork(pool);
    await uow.begin();
    await run(uow.executor, insert(1, 'a', 1));
    // The statement kills its own backend: the COMMIT behind it never runs.
    await expectLater(uow.commitWith(const PgBatchQuery(_kill)),
        throwsA(isA<ConnectionLostException>()));
    expect(uow.isActive, isFalse);
    expect(await rows(), 0);
    expect(await nextBorrowIsClean(), isTrue);
  });
}
