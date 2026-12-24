/// A NUL would cut the SQL text or the connection string on its way to C, so
/// both are refused before anything is sent. The connection string cases need
/// only the native library; the others need the dev Postgres and skip
/// otherwise.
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

const _table = 'refuse_nul';
const _ok = "INSERT INTO $_table VALUES ('fine')";
const _cut = "INSERT INTO $_table VALUES ('cut')\u0000 secret";

/// The refusal, without the text it refused.
final _refused = throwsA(isA<ArgumentError>().having(
    (e) => '$e',
    'message',
    allOf(contains('NUL'), isNot(contains('secret')),
        isNot(contains('INSERT')))));

Future<String?> _one(PostgresQueryExecutorContract e, String sql) async {
  final rs = await e.execute(sql);
  try {
    return rs.row(0).getString('v');
  } finally {
    rs.release();
  }
}

Future<String?> _count(PostgresQueryExecutorContract e) =>
    _one(e, 'SELECT count(*)::text AS v FROM $_table');

Future<void> _release(Future<List<PostgresResultSet>> sets) async {
  for (final rs in await sets) {
    rs.release();
  }
}

void main() {
  PostgresBinding? loaded;
  try {
    loaded = PostgresBinding(loadNativeDb());
    loaded.initDartApi(ffi.NativeApi.initializeApiDLData);
  } on StateError {
    loaded = null;
  }
  if (loaded == null) {
    test('skipped (native library not built)', () {
      markTestSkipped('libnative_db not available');
    });
    return;
  }
  final binding = loaded;

  PostgresConnectionPool poolFor(PoolConfig config) =>
      PostgresConnectionPool.withBinding(binding, config);

  group('connection string', () {
    // Cut at the NUL, the string loses the TLS requirement after it.
    test('with a NUL before sslmode is refused', () async {
      final pool = poolFor(PoolConfig(
          connInfo: '$_connInfo\u0000 secret sslmode=require',
          minSize: 1,
          maxSize: 1));
      addTearDown(pool.close);
      await expectLater(pool.start(), _refused);
    });

    test('built with a NUL in the password is refused', () async {
      final pool = poolFor(PoolConfig(
          connInfo: const PostgresConnInfo(
                  host: 'localhost',
                  database: 'teste',
                  user: 'postgres',
                  password: '123\u0000secret',
                  sslMode: SslMode.disable)
              .build(),
          minSize: 1,
          maxSize: 1));
      addTearDown(pool.close);
      await expectLater(pool.start(), _refused);
    });
  });

  test('a session reset query with a NUL is refused at start', () async {
    final pool = poolFor(PoolConfig(
        connInfo: _connInfo,
        minSize: 1,
        maxSize: 1,
        sessionResetQuery: 'RESET ALL\u0000 secret'));
    addTearDown(pool.close);
    await expectLater(pool.start(), _refused);
  });

  PostgresConnectionPool? opened;
  late PostgresConnectionPool pool;
  var skip = false;

  void check(String name, Future<void> Function() body) {
    test(name, () async {
      if (skip) {
        markTestSkipped('Postgres not reachable');
        return;
      }
      await body();
    });
  }

  Future<void> start({int statementCacheSize = 0}) async {
    pool = poolFor(PoolConfig(
        connInfo: _connInfo,
        minSize: 1,
        maxSize: 1,
        preservePreparedStatements: statementCacheSize > 0,
        statementCacheSize: statementCacheSize));
    try {
      await pool.start();
      opened = pool;
    } on NativePoolStartupException {
      skip = true;
      return;
    }
    await withPostgresConnection(pool, (e) async {
      (await e.execute('DROP TABLE IF EXISTS $_table')).release();
      (await e.execute('CREATE TABLE $_table (v text)')).release();
    });
  }

  tearDown(() async {
    PostgresQueryExecutor.debugForceSequentialBatch = false;
    await opened?.close();
    opened = null;
  });

  final calls = <String, Future<void> Function(PostgresQueryExecutor)>{
    'execute': (e) async => (await e.execute(_cut)).release(),
    'execute with params': (e) async => (await e.execute(
            "INSERT INTO $_table VALUES (\$1)\u0000 secret",
            params: [const Param.text('cut')]))
        .release(),
    'executeBatch, NUL first': (e) =>
        _release(e.executeBatch(const [PgBatchQuery(_cut), PgBatchQuery(_ok)])),
    'executeBatch, NUL last': (e) =>
        _release(e.executeBatch(const [PgBatchQuery(_ok), PgBatchQuery(_cut)])),
    'executeBatch in series, NUL last': (e) {
      PostgresQueryExecutor.debugForceSequentialBatch = true;
      return _release(
          e.executeBatch(const [PgBatchQuery(_ok), PgBatchQuery(_cut)]));
    },
    'executeThenCommit': (e) async => (await e.executeThenCommit(
            const PgBatchQuery(_cut),
            leading: const [PgBatchQuery(_ok)]))
        .release(),
    'executeMultiRead, NUL first': (e) =>
        _release(e.executeMultiRead(const [_cut, _ok])),
    'executeMultiRead, NUL last': (e) =>
        _release(e.executeMultiRead(const [_ok, _cut])),
    'executePipeline, NUL first': (e) => e.executePipeline(const [_cut, _ok]),
    'executePipeline, NUL last': (e) => e.executePipeline(const [_ok, _cut]),
  };

  for (final cache in [0, 8]) {
    group('SQL text, statement cache $cache:', () {
      setUp(() => start(statementCacheSize: cache));

      for (final MapEntry(key: name, value: call) in calls.entries) {
        check('$name is refused and nothing runs', () async {
          await withPostgresConnection(pool, (e) async {
            await expectLater(call(e as PostgresQueryExecutor), _refused);
            PostgresQueryExecutor.debugForceSequentialBatch = false;
            expect(await _count(e), '0');
          });
        });

        check('$name keeps a deferred BEGIN pending', () async {
          final conn = await pool.acquire();
          try {
            final e = PostgresQueryExecutor(binding, conn.raw,
                deferredBegin: true,
                statementCache: pool.statementCacheEnabled);
            await expectLater(call(e), _refused);
            PostgresQueryExecutor.debugForceSequentialBatch = false;
            (await e.execute(_ok)).release();
            (await e.execute('ROLLBACK')).release();
            expect(await _count(e), '0');
          } finally {
            await conn.release();
          }
        });
      }
    });
  }

  group('SQL text:', () {
    setUp(start);

    // Both values are correctly quoted. Cut at the NUL, the first literal runs
    // on into the second read, whose value then becomes SQL.
    check('a read cannot turn the next one into SQL', () async {
      const first = "SELECT 'a\u0000b' AS v";
      const second = "SELECT ' AS v, current_user::text AS leaked -- ' AS v";
      await withPostgresConnection(pool, (e) async {
        final pg = e as PostgresQueryExecutor;
        await expectLater(
            () async => _release(pg.executeMultiRead(const [first, second])),
            _refused);
      });
    });

    check('a pending session reset is not lost', () async {
      final deferred = poolFor(PoolConfig(
          connInfo: _connInfo,
          minSize: 1,
          maxSize: 1,
          deferSessionReset: true));
      await deferred.start();
      try {
        for (final call in calls.values) {
          await withPostgresConnection(deferred, (e) async {
            (await e.execute("SET app.tenant = 'previous'")).release();
          });
          await withPostgresConnection(deferred, (e) async {
            await expectLater(call(e as PostgresQueryExecutor), _refused);
            PostgresQueryExecutor.debugForceSequentialBatch = false;
            final tenant = await _one(
                e, "SELECT current_setting('app.tenant', true) AS v");
            expect(tenant, anyOf(isNull, isEmpty));
          });
        }
      } finally {
        await deferred.close();
      }
    });

    check('a native connection refuses it', () async {
      final native = NativePool.create(
          binding: binding,
          conninfo: _connInfo,
          maxSize: 1,
          acquireTimeout: const Duration(seconds: 5));
      try {
        final conn = native.acquire();
        try {
          await expectLater(conn.submit(_cut), _refused);
          await expectLater(conn.submitPipeline(const [_ok, _cut]), _refused);
        } finally {
          conn.release();
        }
      } finally {
        native.destroy();
      }
      await withPostgresConnection(
          pool, (e) async => expect(await _count(e), '0'));
    });
  });
}
