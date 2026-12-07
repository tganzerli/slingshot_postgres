/// Integration tests for `PostgresUnitOfWork.savepoint`. Requires the dev
/// Postgres; skips if the native lib or the server is missing.
library;

import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io' show Platform;

import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:slingshot_postgres/src/bindings/postgres_binding.dart';
import 'package:slingshot_postgres/src/native/postgres_lib_loader.dart';
import 'package:slingshot_postgres/src/native/postgres_native_pool.dart';
import 'package:test/test.dart';

final _connInfo = Platform.environment['SLINGSHOT_PG_CONNINFO'] ??
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'sp_savepoint';

void main() {
  PostgresBinding? binding;
  try {
    binding = PostgresBinding(loadNativeDb());
    binding.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    binding = null;
  }

  late PostgresConnectionPool pool;
  var skip = binding == null;

  Future<void> sql(PostgresQueryExecutorContract e, String s) async =>
      (await e.execute(s)).release();

  Future<void> insert(PostgresUnitOfWork uow, int id) =>
      sql(uow.executor, 'INSERT INTO $_table VALUES ($id)');

  Future<List<int>> ids() => withTransaction(pool, (e) async {
        final rs = await e.execute('SELECT id FROM $_table ORDER BY id');
        final out = [for (final row in rs.rows) row.getInt(0)!];
        rs.release();
        return out;
      });

  setUp(() async {
    if (skip) return;
    pool = PostgresConnectionPool.withBinding(
        binding!,
        PoolConfig(
            connInfo: _connInfo,
            minSize: 1,
            maxSize: 2,
            acquireTimeout: const Duration(seconds: 3)));
    try {
      await pool.start();
    } on NativePoolStartupException {
      skip = true;
      return;
    }
    await withPostgresConnection(pool, (e) async {
      await sql(e, 'DROP TABLE IF EXISTS $_table');
      await sql(e, 'CREATE TABLE $_table (id int PRIMARY KEY)');
    });
  });

  tearDown(() async {
    if (skip) return;
    await withPostgresConnection(
        pool, (e) => sql(e, 'DROP TABLE IF EXISTS $_table'));
    await pool.close();
  });

  void scenario(String name, Future<void> Function(PostgresUnitOfWork) body) {
    test(name, () async {
      if (skip) {
        markTestSkipped('native library or Postgres not available');
        return;
      }
      final uow = PostgresUnitOfWork(pool);
      await uow.begin();
      try {
        await body(uow);
      } finally {
        await uow.close();
      }
    });
  }

  scenario('a partial error keeps the rest of the transaction', (uow) async {
    await insert(uow, 1);
    await expectLater(uow.savepoint(() async {
      await insert(uow, 2);
      await insert(uow, 1); // duplicate key
    }), throwsA(isA<QueryFailedException>()));
    await insert(uow, 3);
    await uow.commit();
    expect(await ids(), [1, 3]);
  });

  scenario('first statement of the transaction, rolled back', (uow) async {
    await expectLater(uow.savepoint(() async {
      await insert(uow, 1);
      throw const FormatException('app error');
    }), throwsFormatException);
    await insert(uow, 2);
    await uow.commit();
    expect(await ids(), [2]);
  });

  scenario('returns the value and keeps the work', (uow) async {
    final v = await uow.savepoint(() async {
      await insert(uow, 1);
      return 'ok';
    });
    expect(v, 'ok');
    await uow.commit();
    expect(await ids(), [1]);
  });

  scenario('a failing inner scope keeps the outer one', (uow) async {
    await uow.savepoint(() async {
      await insert(uow, 1);
      await expectLater(uow.savepoint(() async {
        await insert(uow, 2);
        throw const FormatException('inner');
      }), throwsFormatException);
      await insert(uow, 3);
    });
    await uow.commit();
    expect(await ids(), [1, 3]);
  });

  scenario('a body that swallows a failure gets it back', (uow) async {
    await insert(uow, 1);
    await expectLater(uow.savepoint(() async {
      await insert(uow, 2);
      try {
        await insert(uow, 1);
      } on QueryFailedException {
        // swallowed
      }
    }), throwsA(isA<QueryFailedException>()));
    await insert(uow, 3);
    await uow.commit();
    expect(await ids(), [1, 3]);
  });

  scenario('without begin()', (_) async {
    await expectLater(PostgresUnitOfWork(pool).savepoint(() async {}),
        throwsA(isA<TransactionStateError>()));
  });

  scenario('a body that ends the transaction', (uow) async {
    await expectLater(uow.savepoint(() async {
      await insert(uow, 1);
      await uow.commit();
    }), throwsA(isA<TransactionStateError>()));
    expect(uow.isActive, isFalse);
    expect(await ids(), [1]);
  });

  scenario('a lost connection propagates as is', (uow) async {
    await expectLater(uow.savepoint(() async {
      await sql(uow.executor, 'SELECT pg_terminate_backend(pg_backend_pid())');
    }), throwsA(isA<ConnectionLostException>()));
  });

  scenario('scopes finishing out of order', (uow) async {
    final first = Completer<void>(), second = Completer<void>();
    final firstOpen = Completer<void>(), secondOpen = Completer<void>();
    // The second scope opens only after the first one's SAVEPOINT is back:
    // a connection runs one statement at a time.
    final a = uow.savepoint(() {
      firstOpen.complete();
      return first.future;
    });
    final aFails = expectLater(a, throwsStateError);
    await firstOpen.future;
    final b = uow.savepoint(() {
      secondOpen.complete();
      return second.future;
    });
    b.ignore();
    await secondOpen.future;
    await insert(uow, 1);
    final held = uow.executor;
    first.complete();
    await aFails;
    // Rollback-only: nothing more is written, nothing can be committed.
    await expectLater(sql(held, 'INSERT INTO $_table VALUES (2)'),
        throwsA(isA<TransactionStateError>()));
    second.complete();
    await expectLater(b, throwsA(isA<TransactionStateError>()));
    await expectLater(uow.commit(), throwsA(isA<TransactionStateError>()));
    expect(uow.isActive, isFalse);
    expect(await ids(), isEmpty);
  });

  scenario('out of order with a statement in flight persists nothing',
      (uow) async {
    final first = Completer<void>();
    final firstOpen = Completer<void>();
    final held = uow.executor;
    final a = uow.savepoint(() {
      firstOpen.complete();
      return first.future;
    });
    final aFails = expectLater(a, throwsStateError);
    await firstOpen.future;
    Future<void>? slow;
    final b = uow.savepoint(() async {
      slow = sql(held, 'INSERT INTO $_table SELECT 1 FROM pg_sleep(0.5)');
      first.complete();
      await slow!.catchError((_) {});
      await sql(held, 'INSERT INTO $_table VALUES (2)');
    });
    b.ignore();
    await aFails;
    await expectLater(b, throwsA(isA<TransactionStateError>()));
    await uow.rollback();
    expect(await ids(), isEmpty);
  });

  scenario('a failed rollback to the savepoint leaves it rollback-only',
      (uow) async {
    await insert(uow, 1);
    final held = uow.executor;
    await expectLater(uow.savepoint(() async {
      await insert(uow, 2);
      // Takes the savepoint away, so the rollback to it fails.
      await sql(uow.executor, 'RELEASE SAVEPOINT slingshot_sp_1');
      throw const FormatException('app error');
    }), throwsFormatException);
    await expectLater(sql(held, 'INSERT INTO $_table VALUES (3)'),
        throwsA(isA<TransactionStateError>()));
    await expectLater(uow.commitWith(const PgBatchQuery('SELECT 1')),
        throwsA(isA<TransactionStateError>()));
    expect(uow.isActive, isFalse);
    expect(await ids(), isEmpty);
  });
}
