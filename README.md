# slingshot_postgres

[![pub package](https://img.shields.io/pub/v/slingshot_postgres.svg)](https://pub.dev/packages/slingshot_postgres)
[![pub points](https://img.shields.io/pub/points/slingshot_postgres)](https://pub.dev/packages/slingshot_postgres/score)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**A PostgreSQL driver for Dart backends that keeps database waits off your isolates: libpq through `dart:ffi`,
with the connection pool running in native threads.**

In a Dart server, the database driver is usually where the language's speed gets lost. This package moves the
expensive part out of the Dart VM: each pooled connection is owned by a native thread that talks to PostgreSQL
through `libpq`, the official client library, and completions come back through Dart native ports. A slow query
occupies an OS thread, never an isolate, so the event loop keeps serving requests under load. Your code sees an
idiomatic `async`/`await` API.

The design was measured against six other drivers (Dart, Go, Java, Node, Python and Rust) in a reproducible
benchmark suite. In a TPC-C workload it led every topology: **712.9 transactions per second** with one connection
and **1,790.2 with four**, against 383.1 and 1,126.5 for the incumbent pure-Dart driver on pub.dev. Behind the same
HTTP framework it served **1.55x to 4.31x** that driver's throughput on the four database-bound endpoints (three
with separated confidence intervals), with a p99 1.6x to 19x lower than Go's. These numbers come from the code
evaluated in the thesis (`dart_db_connector` 0.1.0, tag `tcc-baseline`) on an Apple M4; the method, the limitations
and the steps to reproduce them are in
[`RESULTS.md`](https://github.com/tganzerli/dart_db_connector/blob/main/benchmarks/RESULTS.md). Absolute values
depend on the host: what reproduces is the ordering, which at driver level held on a second, x86_64 machine, while
the HTTP results come from the M4 only.

## Features

- **Native pool, async API:** `PostgresConnectionPool` with acquire timeout, graceful `close()` and optional
  contention metrics for your dashboards.
- **Transactions your way:** `withTransaction`, libpq pipeline mode for bulk writes (`withPipelinedTransaction`),
  `PostgresUnitOfWork.commitWith` to send the last statement and the `COMMIT` in one round-trip (rows back),
  `commitWithLeading` to put setup statements ahead of it in the same round-trip,
  per-transaction diagnostics, and the `UnitOfWork`/`Repository` contract of
  [`slingshot`](https://pub.dev/packages/slingshot).
- **Zero-copy reads:** result rows are decoded in place from the native result, in text or binary format, with
  `numeric` kept exact.
- **Safe pooling:** session state (`SET`, `search_path`, temporary tables, advisory locks) is reset when a
  connection returns, so one request never leaks into the next.
- **TLS:** every libpq TLS mode, tested with `verify-full` and client certificates; passwords are masked in every
  exception.
- **Pre-built:** the native library ships in the package for Linux (x64 and arm64) and macOS (Apple Silicon). You only
  install `libpq`.

## Install

```sh
dart pub add slingshot_postgres
```

The contract package, [`slingshot`](https://pub.dev/packages/slingshot), comes with it. The app needs `libpq` where
it runs, version 14 or later (`apt install libpq5` or `brew install libpq`); see [Native library](#native-library) for AOT and Docker.

## Quickstart

```dart
import 'package:slingshot_postgres/slingshot_postgres.dart';

Future<void> main() async {
  final pool = PostgresConnectionPool(
    const PoolConfig(
      connInfo: 'host=localhost port=5432 dbname=app user=app password=secret',
      maxSize: 4,
    ),
  );
  await pool.start();
  try {
    final answer = await withTransaction<int>(pool, (exec) async {
      final rs = await exec.execute('SELECT 42::int4 AS answer');
      try {
        return rs.row(0).getInt('answer')!;
      } finally {
        rs.release();
      }
    });
    print(answer); // 42
  } finally {
    await pool.close();
  }
}
```

There is no binding to construct and no library to load by hand: the FFI binding is resolved internally, once
per isolate.

## Coming from `postgres`, or using Shelf or Dart Frog

[Migrating from `postgres`](doc/migrating_from_postgres.md) maps connections, parameters, types, transactions and
errors, and lists what has no equivalent yet. `example/06_shelf_server.dart` and `example/07_dart_frog_server.dart`
are small servers on each framework.

## The family

| Package | Role |
|---|---|
| [`slingshot`](https://pub.dev/packages/slingshot) | The contract every driver implements. |
| [`slingshot_postgres`](https://pub.dev/packages/slingshot_postgres) | This driver. |
| [`slingshot_postgres_assets`](https://pub.dev/packages/slingshot_postgres_assets) | Opt-in build hook that bundles this driver's library with `dart build cli`. |
| [`slingshot_mongo`](https://pub.dev/packages/slingshot_mongo) | MongoDB driver. |
| [`orbiter`](https://pub.dev/packages/orbiter) | HTTP backend framework, no database dependency. |
| [`orbiter_postgres`](https://pub.dev/packages/orbiter_postgres) | Kit for `orbiter` + this driver: one row-level-security transaction per request. |

MySQL and SQLite drivers exist in the project and are not published yet.

## Status

Experimental (pre-1.0). Native ABI `MAJOR 2 / MINOR 12`.

## API in detail

- **`PostgresConnectionPool`** and **`PoolConfig`**: the native pool, with an acquire timeout, optional
  instrumentation (`acquireWaitUs`, `queueDepthAtAcquire`) and a graceful `close()`. When no connection frees up
  within `PoolConfig.acquireTimeout`, `acquire()` throws **`PoolExhaustedException`** (carrying the `timeout`); the
  pool stays usable, so the caller can retry, back off or answer `503`.
- **Pool contention for periodic metrics.** With `PoolConfig.instrumentationEnabled`, the pool also accumulates
  what `acquire()` saw, on every path that borrows a connection (`withTransaction` and `PostgresUnitOfWork`
  included). `takeAcquireStats()` returns it as a `PoolAcquireStats` and resets it in the same step: connections
  handed out, total and maximum wait in microseconds, largest waiter queue on arrival, and `acquire()` calls that
  hit `acquireTimeout`. The values are per pool, so per isolate; summing across isolates is up to the caller.
  With instrumentation off the read is all zero.

  ```dart
  // every interval, in each isolate that owns a pool:
  final s = pool.takeAcquireStats();
  log('db.pool', {
    'acquires': s.acquires,
    'waitMeanUs': s.waitMeanUs,
    'waitMaxUs': s.waitMaxUs,
    'queueDepthMax': s.queueDepthMax,
    'timeouts': s.timeouts,
  });
  ```
- **Session reset on release.** `PoolConfig.sessionResetQuery` (default `DISCARD ALL`) runs when a connection
  goes back to the pool, so session state set by one borrower (`SET`, `set_config(..., false)`, `search_path`,
  temporary tables, `LISTEN`, session advisory locks) never reaches the next. A connection returned inside a
  transaction is rolled back first. `PoolConfig.deferSessionReset` moves the same reset to the first statement
  of the next borrow, saving its round trip; with it, session advisory locks and `LISTEN` live until that next
  borrow. `PoolConfig.preservePreparedStatements` keeps statements prepared on the connection across borrows
  (the reset skips `DEALLOCATE ALL` and `DISCARD PLANS`), on release or deferred. With `sessionResetQuery: null`
  nothing runs on release, except a `ROLLBACK` when the borrower left a transaction open, decided from the
  client-side transaction status.
- **Prepared-statement cache.** `PoolConfig.statementCacheSize` (default 0, off) prepares every statement that
  takes the Extended protocol (with `params`, or `binaryResult`) under a name on its first use on a connection,
  and runs the prepared statement afterwards: the server skips parsing and planning. Least-recently-used
  statements beyond the capacity are closed on the server. Needs `preservePreparedStatements` (or
  `sessionResetQuery: null`). A statement made stale by `DEALLOCATE ALL` or a schema change is prepared again and
  re-run once outside a transaction; inside one, the error surfaces (with its SQLSTATE) and the next use prepares
  afresh.
- **Timeouts.** `withTransaction`, `withPostgresConnection`, `PostgresUnitOfWork` and `withPipelinedTransaction`
  take a `timeout`, a client-side deadline for each statement (`COMMIT` included), off by default. A statement
  that hits it is cancelled and drained, and reported as `QueryTimeoutException`; the connection and its session
  stay usable, and an open transaction is aborted, as after any failed statement. When the session cannot be
  ended cleanly (the deadline hit before the statement was fully sent, or the server ignored the cancel for 5 s),
  the connection is reconnected and the statement is reported as `ConnectionLostException`; a statement not fully
  sent never runs. Against a server that stopped answering, that error arrives about 10 s after the deadline. A
  timeout does not prove that a write was not applied: a `COMMIT`, or a statement outside a transaction, may have
  finished just before the cancel.
- **Batches.** `executeBatch` sends several independent statements, each with its own parameters
  (`PgBatchQuery`), in one network round-trip and returns one result set per statement, in order; with the
  statement cache on, every statement goes through it. The first failing statement aborts the rest and is named
  in a `PgBatchQueryFailedException` (a `QueryFailedException` with the statement's `index`); a transaction around the batch stays open for its owner. The capability is the
  `PostgresBatchExecutor` interface, so an executor that wraps another implements it and forwards to keep the
  saving. With a native library older than ABI MINOR 8 the statements run one after the other, with the same
  results.
- **Transactions:** `withTransaction`, `withTransactionOn`, `withPipelinedTransaction` (libpq pipeline mode
  for bulk writes), `withTransactionInstrumented` with `TxDiagnostics`, and `withPostgresConnection` for
  autocommit work on one borrowed connection.
- **`PostgresUnitOfWork`** and **`PostgresRepository<T, K>`**, implementing the `UnitOfWork` and `Repository`
  contracts of `slingshot`.
- **Parameters:** `Param` (`Param.int4`, `Param.text`, `Param.timestamptz`, …, `Param.nullValue(oid)`) bound
  through the Extended Query protocol. A typed `NULL` takes its OID from **`PostgresOid`**, the built-in type
  OIDs: `Param.nullValue(PostgresOid.int4)`. One-dimensional arrays go in binary, nulls allowed:
  `Param.boolArray`, `int2Array`, `int4Array`, `int8Array`, `float8Array`, `textArray` and `uuidArray`, for
  `WHERE id = ANY($1)` with `[Param.uuidArray(ids)]`; an empty list is the empty array. Arrays in results come back as
  lists (see below).
- **Results:** `PostgresResultSet` / `PostgresResultRow` read the native result in place; text and binary
  decoders for the common types, including `numeric` as `PostgresNumeric`. Decoding dispatches on
  **`PostgresType`**, a tag per OID; a column whose OID it does not know (an extension type, for instance) maps to
  `PostgresType.unknown` and comes back as the raw `Uint8List`, so the caller can decode it.
- **Arrays, `time`, `interval` and enums:** an array of a built-in type (`array_agg(id)`, `text[]`, `jsonb[]`, …)
  is a `List` typed by element, with `null` for SQL NULL and nested lists for more dimensions:
  `row.getList<int>('ids')`. `time` is a `Duration` since midnight (`getDuration`) and `interval` a
  `PostgresInterval` of months, days and microseconds (`getInterval`). Text results need `IntervalStyle`
  `postgres` (the server default) or `iso_8601`. An enum has a type of its own in each database, so name it:
  `row.getEnum('status')`, `row.getEnumList('statuses')`; `row['status']` stays the label's bytes. `timetz`,
  composite and range types are not decoded.
- **`json` and `jsonb`:** decoded with `jsonDecode`. The JSON value `null` reads as `null`, the same as SQL
  `NULL`; select `col IS NULL` as well when the difference matters.
- **TLS:** any libpq TLS parameter in the connection string, or **`PostgresConnInfo`** with **`SslMode`** as an
  explicit choice (no default). Tested with `verify-full` and client certificates; a handshake failure reaches
  `NativePoolStartupException` with libpq's reason, and the password is masked in every exception. See
  [Local PostgreSQL with TLS](#local-postgresql-with-tls).

Not included yet: `LISTEN`/`NOTIFY` delivery, streaming replication, multi-host failover beyond libpq's own
host list, Windows.

### Affected rows

`rowCount` counts the rows a statement returned; `affectedRows` is the server's count, which an `UPDATE` or
`DELETE` has without `RETURNING`. It is `null` when there is no count (`BEGIN`, `CREATE TABLE`), so test for `0` explicitly:

```dart
final rs = await uow.executor.execute("UPDATE log SET v = 'seen' WHERE v = 'kept'");
if (rs.affectedRows == 0) throw StateError('nothing to update');
rs.release();
```

### Savepoints

`savepoint` undoes part of a transaction and keeps the rest:

```dart
final uow = PostgresUnitOfWork(pool);
await uow.begin();
try {
  (await uow.executor.execute("INSERT INTO log VALUES ('kept')")).release();
  try {
    await uow.savepoint(() async {
      (await uow.executor.execute('INSERT INTO missing VALUES (1)')).release();
    });
  } on QueryFailedException {
    // Only the savepoint scope was rolled back.
  }
  await uow.commit();
} finally {
  await uow.close();
}
```

One scope at a time on a unit of work (nesting is fine, concurrent calls are not). The failure cases are in the
documentation of `PostgresSavepoints`.

### pgvector

```dart
final rs = await executor.execute(
  r'SELECT embedding FROM item ORDER BY embedding <-> $1 LIMIT 5',
  params: [Param.vector(query)],
);
final first = rs.row(0).getVector('embedding'); // Float32List?
rs.release();
```

The parameter goes untyped, so the server takes the type from the context; where there is none, write `$1::vector`.
`row['embedding']` and `toMap()` return the raw bytes: use `getVector`. `halfvec` and `sparsevec` work the same way:
`Param.halfvec(values)` with `row.getHalfVector(col)` (half precision, widened to `Float32List` on read), and
`Param.sparsevec(PgSparseVector.fromMap(dimensions, {index: value}))` with `row.getSparseVector(col)`. Sparse indices
are 0-based, as in a Dart list.

### bit and varbit

`row[col]` returns a `String` of `0` and `1` for `bit(n)` and `varbit`, in text and binary results. Send them with
`Param.bit('10101')` or `Param.varbit('10101')`; the server checks the length of a `bit(n)` column.

## Behind PgBouncer

Checked against PgBouncer 1.25 and PostgreSQL 16.

**Session mode** (`pool_mode = session`) behaves like a direct connection. It saves no server connections: the
native pool keeps its `maxSize` connections open, per isolate, and each holds one server connection.

**Transaction mode** runs transactions (`withTransaction`, `PostgresUnitOfWork`, `withPipelinedTransaction`),
batches and single statements on any free server connection. Configure it like this:

```dart
PoolConfig(
  connInfo: 'host=pgbouncer port=6432 ...',
  // No session to clean, and the reset would run on whichever server is free.
  sessionResetQuery: null,
  // Only with max_prepared_statements above 0 in PgBouncer (1.21 or later).
  statementCacheSize: 100,
)
```

- **Session state does not work**, with any reset setting: `SET`, `set_config(..., false)`, temporary tables,
  `LISTEN`, session advisory locks and SQL `PREPARE`. Two statements outside a transaction may run on different
  server connections, and what one borrower sets reaches other clients of the pooler, including other
  applications. Keep it inside a transaction: `SET LOCAL`, or `set_config(..., true)`.
- **Without prepared statement support** (`max_prepared_statements = 0`, PgBouncer older than 1.21, or another
  pooler without it) keep `statementCacheSize: 0`. A cached statement that lands on a server connection that does
  not have it fails with SQLSTATE `26000` inside a transaction; outside one it is prepared again and re-run. Do
  not combine `deferSessionReset` with `preservePreparedStatements` either: each borrow that lands on such a
  connection logs an error on the server and pays for the recovery. Up to 0.2.8, the statement cache in this setup
  could also return the result of another client's statement.
- **After a migration** that changes the columns a cached query returns, the query keeps failing with `0A000`
  (`cached plan must not change result type`), also after the application restarts, until you run `RECONNECT` on
  the PgBouncer admin console or the server connection is recycled.
- When PgBouncer cannot reconcile its prepared statements (`DEALLOCATE ALL` typed by hand with the cache on, or a
  session reset that fails part-way) it closes the client connection: that statement is reported as
  `ConnectionLostException` and the next borrow works.
- PgBouncer refuses `options=` in the connection string unless it is listed in `ignore_startup_parameters`.

## Native library

The package ships the native library pre-built in `lib/_native/<os>-<arch>/` for `linux-x64`, `linux-arm64`
and `macos-arm64`. It links dynamically against `libpq`, version 14 or later, which must be installed where the app
runs:

| Platform | Runtime package |
|---|---|
| Debian / Ubuntu | `apt install libpq5` |
| macOS | `brew install libpq` |

There is no binary for macOS on Intel since 0.2.3: build it with
`cmake -S native -B native/build && cmake --build native/build` from the package root and set
`DART_DB_CONNECTOR_NATIVE_LIB_PATH`. Windows is not supported (the native pool uses pthreads).

How the library is found, in order:

1. `DART_DB_CONNECTOR_NATIVE_LIB_PATH`, an absolute path that overrides everything else.
2. The directory of the running executable, or `lib/_native/<os>-<arch>/` next to it.
3. `package:slingshot_postgres/_native/<os>-<arch>/`, the pre-built copy shipped in this package. It
   resolves under `dart run` and `dart test` (JIT) only.
4. `/usr/local/lib`.

**AOT executables** (`dart compile exe`, container images) cannot resolve `package:` URIs at run time, so copy
the library next to the executable:

```dockerfile
FROM dart:stable AS build
WORKDIR /app
COPY . .
RUN dart pub get
RUN dart compile exe bin/server.dart -o /app/server
# Copy the pre-built library of the build platform from the resolved package.
RUN ROOT=$(grep -o '"rootUri": *"file://[^"]*slingshot_postgres[^"]*"' \
        .dart_tool/package_config.json | sed 's|.*file://||; s|"$||') \
    && ARCH=$(uname -m | sed 's/x86_64/x64/; s/aarch64/arm64/') \
    && cp "$ROOT/lib/_native/linux-$ARCH/libnative_db.so" /app/

FROM debian:stable-slim
RUN apt-get update && apt-get install -y --no-install-recommends libpq5 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /app/server /app/libnative_db.so /app/
ENTRYPOINT ["/app/server"]
```

The `grep` finds the package by name in `.dart_tool/package_config.json`. A copy of this recipe made before the
rename looks for `dart_db_connector_postgres`; change the name there when migrating.

**With `dart build cli` (no manual copy).** Add the opt-in companion `slingshot_postgres_assets`, whose build hook
registers the pre-built library as a code asset. `dart build cli` then places it in `bundle/lib/`, where the resolver
finds it without the copy step or the environment variable:

```bash
dart pub add slingshot_postgres_assets
dart build cli -o out          # out/bundle/bin/<app>, out/bundle/lib/libnative_db.*
```

Upgrade the two together (`dart pub upgrade --tighten slingshot_postgres slingshot_postgres_assets`): the bundle
carries the companion's library, not the driver's. Companions after 0.2.4 refuse a driver newer than their library.
Keep the companion's lower bound above 0.2.4: the older ones accept any newer driver, possibly with no warning, and the
solver can go back to them.

Ship the whole `out/bundle/` directory. The companion is separate on purpose: any package with a build hook makes
`dart compile exe` refuse to build the app ("'dart compile' does not support build hooks"), so apps compiled that way
keep using the recipe above.

## Local PostgreSQL with TLS

The connector speaks standard PostgreSQL TLS, so any server with `ssl=on` works. To develop and test with
`sslmode=verify-full`, these are the points where a local setup usually goes wrong.

**The host name must be in the server certificate.** `verify-full` checks the `host` of the connection against the
certificate's subjectAltName. With Docker Compose, a client in another container connects by the service name and a
client on the host by `localhost`, so the SAN needs both:

```bash
printf 'subjectAltName=DNS:postgres,DNS:localhost,IP:127.0.0.1\n' > server.ext
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 \
  -extfile server.ext -out server.crt
```

**The server key needs owner `postgres` and mode `0600`.** The server refuses any other, and a bind mount keeps the
owner from the host. Mount the files read-only elsewhere and copy them in the container's entrypoint:

```sh
#!/bin/sh
set -eu
mkdir -p /etc/pgtls
cp /tls-src/ca.crt /tls-src/server.crt /tls-src/server.key /tls-src/pg_hba.conf /etc/pgtls/
chown -R postgres:postgres /etc/pgtls
chmod 0600 /etc/pgtls/server.key
exec docker-entrypoint.sh postgres -c ssl=on \
  -c ssl_cert_file=/etc/pgtls/server.crt -c ssl_key_file=/etc/pgtls/server.key \
  -c ssl_ca_file=/etc/pgtls/ca.crt -c hba_file=/etc/pgtls/pg_hba.conf
```

**Refuse plain connections** in `pg_hba.conf`, so a misconfigured client fails instead of silently connecting
without TLS:

```
local    all  all        trust
hostssl  all  all  all   scram-sha-256
host     all  all  all   reject
```

**Client certificates are per role.** With `clientcert=verify-full` on a `hostssl` line, the server compares the
certificate's CN with the user name: each role that connects needs its own certificate.

**The client key must be private.** libpq refuses an `sslkey` that group or others can read; `chmod 0600` it.

**CI.** On GitHub Actions, service containers start before the job's steps, so certificates generated in a step
never reach them. Generate them in one step, start PostgreSQL with `docker run` in the next, and wait for it. Do not
bake a private key into an image.

Connecting:

```dart
final pool = PostgresConnectionPool(PoolConfig(
  connInfo: PostgresConnInfo(
    host: 'postgres', // must match the certificate's SAN
    port: 5432,
    database: 'app',
    user: 'app',
    password: 'secret',
    sslMode: SslMode.verifyFull,
    sslRootCert: 'certs/ca.crt',
  ).build(),
  maxSize: 4,
));
```

## Examples

`example/` has runnable programs against a local PostgreSQL: `main.dart`, `01_simple_query.dart`,
`02_transaction.dart`, `03_pipeline_oltp.dart`, `04_diagnostics.dart` and `05_tls.dart`. See
`example/README.md` for the reading order.

## Building the native library yourself

Only needed on an unsupported platform or to change the C code. Requires CMake ≥ 3.20, a C11 compiler and the
`libpq` headers (`apt install build-essential cmake libpq-dev` or `brew install cmake libpq`):

```bash
cmake -S native -B native/build
cmake --build native/build
export DART_DB_CONNECTOR_NATIVE_LIB_PATH=$PWD/native/build/libnative_db.so   # .dylib on macOS
```

## Tests

```bash
dart pub get
dart test
```

Tests that need a database expect PostgreSQL at `localhost:5432` (`dbname=teste user=postgres password=123`)
and skip when it, or the native library, is unavailable. The `vector` tests use a PostgreSQL with pgvector at
`localhost:5435`.

## Benchmarks and research

The project started as an MBA thesis in Software Engineering at the University of São Paulo (USP). The code
evaluated there, the cross-language benchmark suite (harnesses in six languages, Docker topologies, statistical
aggregation) and the results are public at
[tganzerli/dart_db_connector](https://github.com/tganzerli/dart_db_connector): see
[`benchmarks/RESULTS.md`](https://github.com/tganzerli/dart_db_connector/blob/main/benchmarks/RESULTS.md) and the
tag `tcc-baseline` for the evaluated state.

## License

MIT, see `LICENSE`.
