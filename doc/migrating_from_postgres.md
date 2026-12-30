# Migrating from `postgres`

How to move an app from [`postgres`](https://pub.dev/packages/postgres) 3.x to `slingshot_postgres`, keeping your
HTTP framework. Checked with `postgres` 3.9.0 and `slingshot_postgres` 0.2.8 by running the same app (CRUD,
transaction, column types, `verify-full` TLS) on both, against PostgreSQL 16. The error fields
(`PostgresQueryFailedException`, `NativePoolStartupException`) come with 0.3.0.

## Check this first

Stay on `postgres` if your app needs any of these:

- Windows, web or mobile. This driver runs on Linux (x64, arm64) and macOS (Apple Silicon), and needs `libpq`
  installed where the app runs.
- `LISTEN`/`NOTIFY`, streaming replication, or rows delivered as a `Stream`.
- The number of rows an `UPDATE` or `DELETE` changed, without rewriting the statement with `RETURNING`.
- `timetz`, composite, range, geometric and network types, or arrays of them, decoded for you.

The last three have workarounds, described below.

## Connecting

| `postgres` | `slingshot_postgres` |
|---|---|
| `Connection.open(Endpoint(...))`, `Pool.withEndpoints` | `PostgresConnectionPool(PoolConfig(...))`, then `await pool.start()` |
| `Endpoint`, `ConnectionSettings` | `PostgresConnInfo(...).build()`, or any libpq connection string |
| `Pool.withUrl(url)` | `PoolConfig(connInfo: url)`, with libpq's URL parameters only |
| a single `Connection` | a pool with `minSize: 1, maxSize: 1` |
| `maxConnectionCount` (default 1) | `maxSize` (default 10) and `minSize` (default 2; lower it when `maxSize` is 1) |
| `connectTimeout` (default 15 s) | `connectTimeout:` / `connect_timeout=15` (no limit by default) |
| `applicationName` | `applicationName:` / `application_name` |
| `timeZone` | `options='-c timezone=UTC'` in the connection string |
| `withConnection`, `run` | `withPostgresConnection` |
| `runTx` | `withTransaction` |
| `close()` | `pool.close()` |

`start()` opens the connections and throws if the server cannot be reached.

`onOpen`, `maxConnectionAge`, `maxSessionUse`, `maxQueryCount` and `TypeRegistry` have no equivalent. Session state
is reset when a connection returns to the pool, so set it in the connection string (`options`) or inside the
transaction that needs it.

### TLS

The default changes. `postgres` uses `SslMode.require`; libpq uses `prefer`, which falls back to a plain connection.
`PostgresConnInfo` makes you choose a mode. In a plain string or URL, always write `sslmode`.

```dart
// postgres
ConnectionSettings(
  sslMode: SslMode.verifyFull,
  securityContext: SecurityContext()..setTrustedCertificates('ca.crt'),
);

// slingshot_postgres
PostgresConnInfo(
  host: 'db.example.com', database: 'app', user: 'app', password: secret,
  sslMode: SslMode.verifyFull,
  sslRootCert: 'ca.crt', // a file path; sslCert and sslKey for client certificates
).build();
```

## Queries

```dart
// postgres
final result = await pool.execute(
  Sql.named('SELECT id, name FROM item WHERE id = @id'),
  parameters: {'id': 1},
);
final name = result.first.toColumnMap()['name'];

// slingshot_postgres
final name = await withPostgresConnection(pool, (db) async {
  final rs = await db.execute(
    r'SELECT id, name FROM item WHERE id = $1',
    params: [const Param.int4(1)],
  );
  final name = rs.row(0).getString('name');
  rs.release(); // copy what you need first
  return name;
});
```

- **Parameters are positional** (`$1`, `$2`) and typed with a `Param` factory. There is no `@name` form and no type
  inference from the Dart value. `NULL` is `Param.nullValue(PostgresOid.text)`.
- **Several statements in one string** (without `params`) return the result of the **first** one; `postgres` returns
  the last. Run them one at a time.
- **Prepared statements:** there is no `prepare()`. Set `statementCacheSize` together with
  `preservePreparedStatements: true`, and repeated statements are prepared for you.

### Affected rows

`rowCount` counts returned rows, so it is 0 after a plain `UPDATE`. Read `affectedRows`:

```dart
final rs = await db.execute(
  r'UPDATE item SET qty = qty + 1 WHERE id = $1',
  params: [Param.int4(id)],
);
final affected = rs.affectedRows; // int?, null for BEGIN or CREATE TABLE
```

## Column types

| PostgreSQL | `postgres` | `slingshot_postgres` |
|---|---|---|
| `int2`, `int4`, `int8`, `float8`, `bool`, `text`, `uuid` | `int`, `double`, `bool`, `String` | the same |
| `json`, `jsonb` | decoded value | the same |
| `bytea` | `List<int>` | `Uint8List` |
| `numeric` | `String` | `PostgresNumeric`, exact; `toString()` gives the text |
| `timestamptz` | UTC `DateTime` | the same |
| `timestamp`, `date` | UTC `DateTime` | **local** `DateTime` with the same date and time fields |
| arrays of the types above | `List` | `List`, typed by element (`getList<int>`) |
| `time` | `Time` | `Duration` since midnight (`getDuration`) |
| `interval` | `Interval` | `PostgresInterval` (`getInterval`) |
| enum | undecoded bytes | raw bytes; `getEnum` / `getEnumList` give the labels |

For `timestamp` and `date`, code that compares with UTC values must rebuild them with
`DateTime.utc(v.year, v.month, v.day, v.hour, v.minute, v.second, v.millisecond, v.microsecond)`.

For the types that come back as raw bytes, convert in SQL: `period::text` gives a `String`. Array **parameters**
work (`Param.textArray`, `Param.int4Array`, …).

## Transactions

```dart
// postgres
await pool.runTx((tx) async {
  await tx.execute(r'...');
  await tx.rollback();
}, settings: TransactionSettings(isolationLevel: IsolationLevel.serializable));

// slingshot_postgres
await withTransaction(pool, (tx) async {
  await tx.execute('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE'); // first statement
  await tx.execute(r'...');
  throw const Abandon(); // your own exception: rolls back, and reaches the caller
});
```

Returning from the body commits. There is no `rollback()` inside `withTransaction`; throw, or drive a
`PostgresUnitOfWork` yourself and call `rollback()`.

## Errors

| `postgres` | `slingshot_postgres` |
|---|---|
| `ServerException` | `PostgresQueryFailedException` (`sqlState`, `constraintName`, `serverMessage`, `sql`) |
| `UniqueViolationException`, `ForeignKeyViolationException` | no subclass, check `sqlState` (`23505`, `23503`) |
| `TimeoutException` of a query | `QueryTimeoutException` from `timeout:`, or `57014` from `statement_timeout`, see below |
| `ConnectionClosedException` | `ConnectionLostException` |
| no connection free in the pool | `PoolExhaustedException` |
| server unreachable | `NativePoolStartupException` from `pool.start()` |

`PostgresQueryFailedException` is a `QueryFailedException`, so a `catch` of the latter still works. Its `code` is
`null`: decide on `sqlState` and `constraintName`, not on the message text, which follows the server's
`lc_messages`.

```dart
try {
  await tx.execute(r'INSERT INTO users (email) VALUES ($1)', params: [Param.text(email)]);
} on PostgresQueryFailedException catch (e) {
  if (e.sqlState == '23505' && e.constraintName == 'users_email_key') {
    // the e-mail is taken
  }
  rethrow;
}
```

A failed statement aborts the transaction, so to carry on inside it, wrap the statement in `savepoint`, or use
`INSERT ... ON CONFLICT DO NOTHING RETURNING id`, as the [examples](../example/) do.

### Timeouts

`postgres` cancels a query after 5 minutes by default and takes a `timeout:` per call. Here there is no default and
`execute` takes none: set it on the helper or unit of work that runs the statements, and it bounds each of them,
`COMMIT` included.

```dart
await withTransaction(pool, (tx) => tx.execute(sql), timeout: const Duration(seconds: 2));
await withPostgresConnection(pool, (db) => db.execute(sql), timeout: const Duration(seconds: 2));
```

The statement is cancelled and throws `QueryTimeoutException`; with a server that stopped answering, it ends in
`ConnectionLostException`. The server can bound a statement too:

```dart
// for every connection of the pool
'... options=\'-c statement_timeout=5000\''

// or for one transaction
await tx.execute("SET LOCAL statement_timeout = '2s'");
```

Its cancel arrives as `PostgresQueryFailedException` (`sqlState` `57014`), not `QueryTimeoutException`, and it does
not cover a server that stops answering.

## With Shelf or Dart Frog

Create one pool per isolate, start it before serving, and close it on shutdown.

- Shelf: [`example/06_shelf_server.dart`](../example/06_shelf_server.dart)
- Dart Frog: [`example/07_dart_frog_server.dart`](../example/07_dart_frog_server.dart)

For AOT builds and container images, `libnative_db` has to travel with the executable: see
[Native library](../README.md#native-library).
