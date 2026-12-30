# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/). The package follows semver; the native library
(`libnative_db`) carries its own ABI version, `MAJOR.MINOR`, checked at load time: a different MAJOR is fatal, an
older MINOR than the Dart side expects is a warning.

## 0.3.0

**If you use `statementCacheSize` behind a pooler in transaction mode without prepared statement support, upgrade:**
up to 0.2.8 a query could return the result of another client's statement, with no error (see "Fixed"). If you cannot
upgrade yet, set `statementCacheSize: 0`, the default: it avoids this fault and the libpq one, also under "Fixed".

**Upgrading from 0.2.x**

- A `^0.2.x` constraint does not reach this release: change it to `^0.3.0`. With the Orbiter kit, move
  `orbiter_postgres` to `^0.3.0` too, because its 0.2.0 accepts this driver only up to 0.2.x.
- **With `slingshot_postgres_assets`, move both packages to 0.3.0.** The fix above is in the native library (ABI
  2.12). If you build the library yourself, or point `DART_DB_CONNECTOR_NATIVE_LIB_PATH` at one, rebuild it: an older
  one only raises a warning.
- Go through the behaviour changes below.

**Behaviour changes:**

- **Breaking:** `PostgresResultSet` has a new member, `affectedRows`, and `PostgresResultRow` has `getDuration`,
  `getInterval`, `getList`, `getEnum` and `getEnumList`. A class of yours that `implements` either of them (a test
  fake, a wrapper) must declare them, or `noSuchMethod`, to compile.
- `time`, `interval` and arrays of the built-in types the package decodes are now decoded. They were raw
  `Uint8List`, so code that parsed those bytes must use the decoded value instead.
- `PostgresType` has three new values, `time`, `interval` and `array`: an exhaustive `switch` over it must handle
  them.
- A `json` / `jsonb` cell holding the JSON value `null` now reads as `null`, as SQL NULL does; `col IS NULL` in the
  query tells them apart.
- An array holding `infinity`, or another date that `DateTime` cannot hold, now throws `FormatException` when read
  (`toMap()` included), as the scalar does.
- An `interval` that is `infinity` or `-infinity` (PostgreSQL 17) throws `FormatException` when read, `toMap()`
  included. So does, in a text result, any `interval` under `IntervalStyle` `postgres_verbose`, and under
  `sql_standard` one that is zero or has years, months or days.
- `jsonEncode` rejects a row where it used to write the raw bytes, when the row holds a `time`, `time[]`, `date[]`,
  `timestamp[]`, `timestamptz[]` or `numeric[]` column, or a `float4[]` / `float8[]` with `NaN` or an
  infinity.

- `withPipelinedTransaction` with a `timeout`: one under 1 ms used to mean no deadline and now means 1 ms; and a
  transaction still open after a timeout is put in the failed state by a statement that fails on purpose, which shows
  in the server log.

### Added

- `PostgresResultSet.affectedRows`: how many rows an `UPDATE`, `DELETE` or `INSERT` affected, also without
  `RETURNING`. It is `null` when the server reports no count. Native ABI 2.12: `get_cmd_tuples`; with an
  older library it is `null`, so rebuild it.
- `withTransaction`, `withPostgresConnection` and `PostgresUnitOfWork` take a `timeout`: a client-side deadline for
  each statement, which throws `QueryTimeoutException`. Until now only `withPipelinedTransaction` had one. Zero or
  negative throws `ArgumentError`; there is no default.
- A statement the server rejects now throws `PostgresQueryFailedException`, a `QueryFailedException` with
  `sqlState` and `constraintName`. `code` stays `null` and the message is unchanged. `PgBatchQueryFailedException`
  is one too.
- `NativePoolStartupException`, thrown by `PostgresConnectionPool.start()`, is exported.
- Native ABI 2.11: `get_error_field`. With an older library `constraintName` is `null`; rebuild it.
- Arrays of the built-in types the package decodes become lists typed by element (`List<int?>`, `List<String?>`, …), nested for more
  dimensions; `getList<T>` reads them.
- `time` decodes to a `Duration` (`getDuration`) and `interval` to the new `PostgresInterval` (`getInterval`).
- `getEnum` and `getEnumList` read an `enum` column and an array of one.
- `PostgresOid` constants for `time`, `interval` and the array types.

### Documentation

- README: what works behind PgBouncer, in session and in transaction mode.
- A guide to migrate from the `postgres` package (`doc/migrating_from_postgres.md`) and two server examples, with
  Shelf and with Dart Frog (`example/06_shelf_server.dart`, `example/07_dart_frog_server.dart`). `shelf` and
  `dart_frog` are new `dev_dependencies` only.

### Fixed

- Behind a pooler in transaction mode without prepared statement support, the statement cache could return the
  result of another client's statement, with no error: two connections used the same statement name. Names now
  carry a random token per connection (`_ss<token>_<n>`, `_rp<token>_<generation>_<index>`); in such a setup a
  cached statement now fails with SQLSTATE `26000` inside a transaction, and is prepared again outside one.
  Rebuild the native library.
- Reading a `json` / `jsonb` cell holding the JSON value `null`, in text or binary results, threw a type error
  (`toMap()` included).
- With `statementCacheSize` on and a libpq older than 17 (Debian 12, Ubuntu 22.04 and 24.04), the pre-built Linux
  library killed the process with `undefined symbol: PQsendClosePrepared` the first time a statement left the
  cache. It now closes the statement with `DEALLOCATE` on those versions. libpq 14 is the oldest one supported; the
  README now says so.

## 0.2.8

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.8.** The fixes are in the native library. An app built
with `dart build cli` loads the one bundled by the companion, so an older companion keeps the faults below, possibly with
no warning: the ABI is the same (2.10). If you build the library yourself, rebuild it.

**Behaviour changes**, detailed below:

- A statement libpq fails to send (in a batch, with parameters, or carrying a deferred `BEGIN` or session reset) now
  throws `ConnectionLostException` and costs the session, so an open transaction is rolled back.
- Against a server that stops answering, the cancel request and the `ROLLBACK` of a failed pipeline now wait at most
  5 s, then the session is given up and `ConnectionLostException` can be thrown where the call used to hang. A query
  with no timeout, the default, still waits for as long as the server is silent.
- More than 65535 parameters now throws `ArgumentError`.

### Fixed

- A statement that libpq fails to send no longer gets the ones queued before it committed. It happened in
  `executeBatch`, `commitWith`, `commitWithLeading` and in statements carrying a deferred `BEGIN` or session reset: the
  call threw, but earlier statements of a batch were still committed (in autocommit, or by a later `commit()` of the
  transaction), and the session could be left inside a transaction. The session is now given up and the call throws
  `ConnectionLostException`. As with any lost connection, a `COMMIT` that was itself part of the batch and was queued
  before the failure may still run.

- A parameterised statement that libpq fails to send now gives the session up too. With no `BEGIN` or session reset
  pending and the statement cache off, the call threw `QueryFailedException` (or `QueryTimeoutException` with a
  timeout) and kept the connection, although part of the request could be left in libpq's buffer: the next statement
  could then get the failed one's error, or never return. The call now throws `ConnectionLostException`, the session
  reconnects and an open transaction is rolled back.

- A server that stops answering no longer holds the pool through a cancel or a `ROLLBACK`. The cancel request libpq
  sends blocks with no deadline of its own, so a query timeout never fired, `poolCancel` and `close()` did not return,
  even with every connection idle, and the `ROLLBACK` after a failed pipeline waited forever. Each now waits up to 5 s.
  A session whose cancel or `ROLLBACK` did not finish runs nothing else: the query in flight, or the next statement of
  the same borrow, throws `ConnectionLostException`. Against a silent server, a query with a timeout fails after the
  timeout plus up to 5 s for the cancel and 5 s for the reconnect. The host name lookup of a reconnect is not bounded by
  any of these.

### Changed

- A cancel the server takes more than 5 s to accept now costs the session.
- A statement with more than 65535 parameters, the most PostgreSQL accepts, is now refused with `ArgumentError` before
  anything is sent. It used to throw `QueryFailedException` (`QueryTimeoutException` when a timeout was set), and in a
  batch the statements before it ran.

## 0.2.7

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.7.** The companion 0.2.6 accepts no driver newer than
0.2.6, so an app that depends on it stays without the fix below. The native library is the same as in 0.2.6.

### Fixed

- `ConnectionLostException.reconnected` is now `true` when the slot was already back as the loss was surfaced, on the
  exception of the failed statement and on the ones `commit()`, `rollback()` and `commitWith()` raise after it. It was
  always `false`, and `toString()` always said "slot not yet reconnected".

## 0.2.6

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.6.** An app built with `dart build cli` loads the
library bundled by the companion, so an older companion keeps the native fault below, possibly with no warning: the
ABI is the same (2.10).

### Changed

- **Behaviour change:** `Param.timestamp` now stores the date and time fields of the `DateTime` it is given, as its
  documentation says. It sent the UTC instant, so in a process outside UTC a local `DateTime(2026, 1, 1, 12)` was stored
  as another hour (15:00 at UTC-3). A `DateTime` in UTC, and a process running in UTC, store what they did before.
  Before upgrading, if the process is outside UTC and passes local values:
  - rows already written hold UTC, so the same column would mix both; convert them, or pass `value.toUtc()` to keep
    writing UTC;
  - on a `timestamptz` column, a session in UTC read the old value as the right instant; use `Param.timestamptz` there.

### Fixed

- Reading `infinity` or `-infinity` from a `timestamp`, `timestamptz` or `date` column throws a `FormatException` that
  names the type and says the value is `infinity/-infinity`, in text and in binary results. Before, a binary
  `timestamp` or `timestamptz` threw a `RangeError` and a text one `Invalid date format`, as a text `date` did; code
  that caught the `RangeError` now gets a `FormatException`. To read such a value, cast it in the query
  (`column::text`).
- Reading a `timestamp`, `timestamptz` or `date` beyond what `DateTime` can represent (past the year 275760) throws a
  `FormatException` that names the type, in text and in binary results. Before, some `date` values came back as a
  different date with no error, and the other cases threw a `RangeError`, an `ArgumentError`, a `Time out of range` or
  an `Invalid date format`. To read such a value, cast it in the query (`column::text`).
- Text results now decode a `timestamptz` whose offset has seconds (`-03:06:28`, dates before standard time) and a
  `date`, `timestamp` or `timestamptz` before Christ (`… BC`). Both threw `Invalid date format`. Years are astronomical,
  as `DateTime` counts them: 1 BC is year 0.
- When libpq failed to queue a statement of a pipeline (`executePipeline`, `withPipelinedTransaction`), which on a
  working connection takes running out of memory, the connection stayed in pipeline mode: later statements on it failed,
  and the statements already queued ran together with the next pipeline, although their call had thrown. The connection
  is now replaced and the call throws `ConnectionLostException`; as for any lost connection, work whose `COMMIT` the call had
  already queued, its own or inside a `CALL` to a procedure, may or may not be committed. The fix is in the native library.

## 0.2.5

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.5.** The companion 0.2.4+1 accepts no driver newer than
0.2.4, so an app that depends on it stays without the fixes below. The native library is the same as in 0.2.4.

### Fixed

- **Security:** a `text`, `varchar`, `bpchar`, `json` or `numeric` parameter with a NUL character was cut at it, with no
  error, so the server compared or stored a shorter value than the one bound: a filter could match another row, and
  `set_config` could set another tenant. It now throws `ArgumentError` before the statement is sent, as `Param.textArray`
  already did; so does `Param.jsonb`, which the server refused. Update if external text can reach a parameter.
- **Security:** SQL text and connection strings were also cut at a NUL character. The end of a statement, such as its last
  condition, was dropped; in `executeMultiRead`, a value in one read could turn a value of the next into SQL, even with
  both quoted correctly; and a connection string lost the options after it, such as `sslmode=verify-full`. Each now throws
  `ArgumentError` before anything is sent; a `sessionResetQuery` with one is refused by `start()`. Update if external
  text can reach either.
- `Param.numeric` kept only the low 8 bits of each character, so text that is not a number could arrive as one. A
  character outside ASCII now throws `ArgumentError`.
- `Param.float4` sent a finite value too large for a `float4` as `Infinity`. It now throws `ArgumentError`.

## 0.2.4

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.4.** An app built with `dart build cli` loads the
library bundled by the companion, so an older companion keeps the native faults below, possibly with no warning.

### Fixed

- With several hosts (`host=a,b`), a host that stopped answering used up the 5 s reconnect budget, and every retry
  started from it again, so the hosts after it were never reached. A reconnect now splits the 5 s between the hosts;
  one that refuses leaves its time to the next ones, and an error reported by the server, such as a bad password,
  still ends the attempt, as in the first connection. With two hosts, a first host that takes more than 2.5 s to
  connect is therefore passed over, and is not reconnected to while the second is down. A single host,
  `load_balance_hosts=random` and `target_session_attrs=prefer-standby` reconnect as before. Still open: a single name
  that resolves to several addresses does not get past the first one while that one does not answer.
- A cancel sent while the connection was being re-established read the cancel key as libpq freed it. The worker now
  prepares the key once per session, and a cancel during a reconnect is dropped. Only the internal binding sends such
  a cancel; the public API does not.

## 0.2.3

**With `slingshot_postgres_assets`, upgrade both packages to 0.2.3.** An app built with `dart build cli` loads the
library bundled by the companion, so an older companion keeps the native faults below, possibly with no warning.

### Removed

- The pre-built library for macOS on Intel (`macos-x64`): Homebrew no longer supports it. On those machines, build the
  library from the package's `native/` directory and point `DART_DB_CONNECTOR_NATIVE_LIB_PATH` at it.

### Fixed

- A connection whose socket got a file descriptor of 1024 or more, which happens when the process already holds that
  many files and sockets, aborted the process on Linux at its first query, and on macOS failed with
  `ConnectionLostException`. The native worker waited with `select()`, which cannot represent such a descriptor; it
  now uses `poll()`. The ABI is unchanged (2.10).
- Reconnecting after a lost connection could give up when the first address refused, without trying the next one:
  with a multi-host `host=a,b` on Linux over a network, and on macOS with `localhost` resolving to `::1` first and the
  server on IPv4 only. The first connection was not affected. Still open: an address that never answers uses up the
  5 s reconnect budget, and every retry starts from it again, so the addresses after it are not reached.
- The library documentation listed MySQL classes and an isolate worker pool that this package does not have, and the
  examples README said that values could not be bound as parameters.

## 0.2.2

### Fixed

- The build hints in the missing-library, ABI-mismatch and unknown-port-code messages named a path of the source
  repository (`packages/slingshot_postgres/native`), which does not exist in the published package. All three now say
  `cmake -S native -B native/build && cmake --build native/build`, run from the package root.

The native library is unchanged: `lib/_native/` is the one of 0.2.1 (ABI 2.10).

## 0.2.1

### Changed

- With `deferSessionReset` and `preservePreparedStatements`, the session reset that rides the first Extended
  statement of a borrow is sent as named prepared statements (`_rp…`), prepared once per session, instead of being
  parsed again on every borrow. They show up in `pg_prepared_statements`. Native library ABI MINOR 10
  (`pool_set_named_prefixes`); an older library keeps the reset unnamed.

## 0.2.0

### Added

- pgvector `vector`: `Param.vector(values)` and `row.getVector(col)`, in text and binary results. `row[col]` still
  returns raw bytes for the type. No change to the native library.
- pgvector `halfvec` and `sparsevec`, the same way: `Param.halfvec(values)` with `row.getHalfVector(col)`, and
  `Param.sparsevec(value)` with `row.getSparseVector(col)`. New value type `PgSparseVector` (0-based indices).
- `Param.bit(bits)` and `Param.varbit(bits)`, from a `String` of `0` and `1`.

### Changed

- `bit` and `varbit` columns decode to a `String` of `0` and `1` (`row[col]`, `toMap()`), in text and binary
  results. They used to come back as raw bytes.

### Fixed

- A failed statement in `executePipeline` or `withPipelinedTransaction` was not reported, and the worker rolled back
  the caller's transaction, so the statements that followed ran in autocommit. It now throws `QueryFailedException`
  with the statement and the server's message, and the caller's transaction stays aborted until their `ROLLBACK`.
  A `COPY` inside a pipeline drops the session (`ConnectionLostException`). Needs the native library at ABI 2.9.
- A first statement that never reached the server (a parameter that fails to encode, or a refused submit) dropped the
  deferred `BEGIN`: the statements that followed ran in autocommit and `rollback()` undid nothing. It now stays
  pending, and so does a deferred session reset that was to ride on that same request.
- A `COPY` sent through `executeBatch`, or through `execute` with parameters when `statementCacheSize` > 0, left the
  worker spinning at full CPU past the timeout, with the connection never handed back and the backend held in
  `COPY`. On these two paths it now throws `ConnectionLostException` at once and the slot reconnects, as the Simple
  path already did. `COPY` stays unsupported.
- The same `COPY` through `execute` with parameters or `binaryResult: true` and the statement cache off broke in the
  result decoder and handed the connection back still in `COPY`; with a deferred `BEGIN` or a pending session reset
  it hung the worker past the timeout. It now throws `ConnectionLostException` and the slot reconnects at once. On
  that uncached path the worker also drains the whole result before replying, so the timeout covers the reply up to
  `ReadyForQuery`, as `pool_submit_query_params` documents, instead of stopping at the first result. A link that
  dies after the result is complete is now handled as on the Simple path: `QueryFailedException` with the
  connection error, instead of the abort (`QueryTimeoutException` when a timeout is set) it raised before.

## 0.1.18

### Added

- `PostgresUnitOfWork.savepoint(body)`: runs `body` under a savepoint, released when it returns and rolled back when
  it throws, leaving the rest of the transaction usable. Nestable; two round-trips each. New capability interface
  `PostgresSavepoints`. No change to the `UnitOfWork` contract or to the native library.

### Fixed

- A connection released while a statement was still running (`close()`, `rollback()`, `commit()` or the end of
  `withPostgresConnection` with a statement not awaited) went back to the pool with its transaction open, and the next
  borrower committed it. The release now waits for the statement and then rolls back. Without a statement timeout it
  waits for as long as the statement runs.
- An executor kept after its unit of work or borrow ended could still send, in autocommit, on a connection that may
  already belong to someone else.
- An error thrown by the body of `withTransaction` while a statement was still running was replaced by the error of
  the refused rollback.
- A failed `COMMIT` inside `withTransaction` surfaced as `TransactionStateError` instead of the server's error.

### Changed

- Using an executor after `commit`, `rollback`, `close` or the end of `withPostgresConnection` throws
  `TransactionStateError`.
- A second operation on an executor while one is running throws `QueryFailedException` (before, the native library
  usually refused it, but not between the steps of a multi-step operation).
- With a native library older than ABI MINOR 6, the release cannot tell that a transaction is open: with
  `sessionResetQuery: null`, or a custom reset that runs inside a transaction, it is not rolled back.

## 0.1.17

The pubspec declares the supported platforms (Linux and macOS, the targets of the pre-built native library), so
pub.dev no longer lists Android, iOS and Windows. No code change; `lib/_native` is the one of 0.1.16.

## 0.1.16

### Added

- `PostgresUnitOfWork.commitWithLeading(leading, last)`: ends the unit of work with some statements, then its last
  statement, then the `COMMIT`, in ONE network round-trip, returning the result set of the last statement. Same
  contract as `commitWith`, which is this with no leading statements. New capability interface
  `PostgresCommitWithLeading`, implemented by `PostgresUnitOfWork`; fakes and wrappers of `UnitOfWork` keep
  compiling.
- `PgBatchQueryFailedException`: a statement of a batch failed, with its `index` in the list. Thrown by
  `executeBatch`, `commitWith` and `commitWithLeading` when the server rejects a statement (a batch that could not
  be sent, or came back short, stays a plain `QueryFailedException`). It extends `QueryFailedException`,
  so code that catches `QueryFailedException` is unaffected; a caller that sends a setup statement ahead of its own
  can now tell which one failed without comparing SQL.

No change to the native library or its ABI.

## 0.1.15

### Added

- `PostgresUnitOfWork.commitWith(PgBatchQuery)`: ends the unit of work with its last statement and the `COMMIT` in
  ONE network round-trip, returning the statement's result set. Both go in one batch under a single Sync, so a
  failing statement makes the server skip the `COMMIT`: its `QueryFailedException` propagates and the transaction
  is rolled back. A failing `COMMIT` (a deferred constraint, a serialization failure) raises the new
  `PostgresCommitFailedException`, with the server's error as `cause`. The unit is closed and the connection
  returned on every exit; there is no second `COMMIT`. Works with the statement cache and with
  `sessionResetQuery: null`. With a native library older than ABI MINOR 8 the two statements run in series, with
  the same results and exceptions. No native or ABI change.
- `PostgresCommitWith`: the capability as an interface of its own, so fakes and wrappers of `UnitOfWork` keep
  compiling; code that takes any unit of work checks for it and otherwise runs `execute` then `commit`.
- `ConnectionLostException` is exported by `package:slingshot_postgres`: `commit`, `rollback` and `commitWith` throw
  it, and catching it no longer needs an import of `package:slingshot`. It is the core's own type, so importing both
  packages does not conflict.

## 0.1.14

### Added

- `executeBatch` on `PostgresQueryExecutor`: several independent statements, each with its own parameters, in ONE
  network round-trip (`PgBatchQuery`), returning one result set per statement, in order. Values travel as Extended
  Protocol parameters (binary results available), a pending BEGIN or session reset rides the same round-trip, and
  with `PoolConfig.statementCacheSize` > 0 every statement goes through the statement cache. The first failing
  statement aborts the rest and is named in the `QueryFailedException` (with its SQLSTATE on the native path); a transaction around
  the batch is left to its owner. A stale cached statement outside a transaction re-runs the batch once.
- `PostgresBatchExecutor`: the capability as an interface of its own, so wrapping executors keep compiling; a
  wrapper implements it and forwards to get the round-trip saving.
- Native ABI MINOR 8: `pool_submit_batch`. With an older native library `executeBatch` runs the statements one
  after the other, with the same results.

## 0.1.13

### Added

- `PoolConfig.statementCacheSize`: a per-connection cache of server-side prepared statements, off by default (0).
  When on, a statement that takes the Extended protocol (with `params`, or `binaryResult`) is prepared under a name
  on the first use of its SQL on a connection, and later uses on that connection run the prepared statement, so
  the server skips parsing and planning. Keyed by the SQL text plus the parameter types; the least recently used
  statements beyond the capacity are evicted and closed on the server. Requires `preservePreparedStatements` (or
  `sessionResetQuery: null`); `start` throws otherwise.
- A cached statement that went stale (SQLSTATE 26000 after `DEALLOCATE ALL`, or 0A000 `cached plan must not change
  result type` after a schema change) is prepared again and the query re-run once, when the connection is outside
  a transaction. Inside a transaction the server has already aborted it: the `QueryFailedException` is thrown and
  the next use prepares afresh. On the cached path, error messages end with ` [SQLSTATE xxxxx]`.
- Native ABI MINOR 7: `pool_submit_query_cached`, `pool_set_statement_cache_capacity` and `get_error_sqlstate`.
  The new Dart side loads an older library with the usual warning; the cache then refuses to start.

### Fixed

- A query that hit its timeout on the simple, parameterised, multi-read or pipeline path left the connection
  unusable: libpq kept the cancelled statement in progress, every later statement on that connection failed with
  `QueryTimeoutException`, and the pool kept handing it out. The worker now cancels and drains the statement to
  its end before reporting the timeout, so the connection and its session stay usable.
- When a statement cannot be ended cleanly (the deadline hit before it was fully sent, the server did not end it
  within 5 s of the cancel, or a read failed with the link still up), the session is now given up: the connection
  is reconnected and the statement is reported as `ConnectionLostException`, on every path. Before, some of these
  cases reported a plain failure, and a following statement of the same transaction could run on the fresh
  session outside the transaction. A statement not fully sent is never completed afterwards, so it does not run
  after the caller was told it failed. The cancel itself is a blocking `PQcancel`; with the server unreachable it
  can take longer than the 5 s window.

## 0.1.12

### Added

- One-dimensional array parameters, sent in binary with nulls allowed: `Param.boolArray`, `Param.int2Array`,
  `Param.int4Array`, `Param.int8Array`, `Param.float8Array`, `Param.textArray` and `Param.uuidArray`, for
  `WHERE id = ANY($1)` without building a string. Elements are validated by the scalar encoders (a malformed uuid
  or an out-of-range `int2`/`int4` throws `ArgumentError`). `Param.untypedArrayOfNulls(n)` sends an array of `n`
  NULLs with no element type, typed by the server from context. `PostgresOid` gains the seven array OIDs.

- `PoolConfig.preservePreparedStatements`: a session reset that keeps statements prepared on the connection across
  borrows. It leaves out `DEALLOCATE ALL` and `DISCARD PLANS` and clears the rest of the session state, on release
  and with `deferSessionReset`. Statements prepared with SQL `PREPARE` survive too. Requires the default
  `sessionResetQuery`; `start` throws otherwise.

### Fixed

- With `sessionResetQuery: null`, a connection returned inside a transaction (open or failed) went back to the pool
  with the transaction still open, and the next borrower inherited it and its locks. It is now rolled back on
  release, decided from the client-side transaction status, so a release outside a transaction still sends nothing.

## 0.1.11

### Fixed

- When the server ends the session during a simple-protocol statement (for example `pg_terminate_backend`), the
  statement raises `ConnectionLostException` and the slot is reconnected at once. Before, it raised
  `QueryFailedException` with the server's FATAL message, the slot stayed marked healthy over a dead link, and the
  loss only surfaced on the next statement. When an earlier statement of the same string completed before the link
  died, nothing changes: the FATAL still raises `QueryFailedException`, and the loss is reported on the next
  statement, so work the server did is not reported as lost.
- After a `ConnectionLostException`, the executor refuses every later `execute`, `executeMultiRead` and
  `executePipeline` by rethrowing that same exception, which names the statement that was lost. The native worker
  reconnects the slot while the connection is still leased, so before this a statement issued after the loss ran on
  the fresh session in autocommit: a write made inside a unit of work was committed at once, while the following
  `commit()` reported that nothing had been committed. A new lease gets a new executor and is not affected.

No API or ABI version change (still `MAJOR 2 / MINOR 6`). The native library in `lib/_native/` is rebuilt for all
four platforms, since the first fix lives in the native worker.

## 0.1.10

### Fixed

- `PostgresRepository` releases the result set of every operation (`findAll`, `findById`, `insert`, `update`,
  `delete`) before returning, also when the row mapper throws. Before, each `PGresult` stayed allocated until the
  finalizer ran, which the GC schedules without seeing native memory. The row mapper must decode the values it
  needs: a `PostgresResultRow` kept for later now throws `StateError` when read.
- A `QueryPhaseSink` or `PoolDiagnosticsSink` that throws no longer replaces the outcome it observes. Before, a
  throwing query sink discarded the ready result set and handed its own exception to the caller, and a throwing
  transaction sink hid the `BEGIN` or body error, or made a committed `withTransactionInstrumented` look failed.
  The sink's exception now goes to the current zone (`Zone.handleUncaughtError`); the caller gets the result or
  the original error. No API or ABI version change.

## 0.1.9

### Fixed

- The native library exports only its public ABI (the functions of `native_db.h` and `native_pool.h`), 27
  symbols instead of 78. Its own copy of the Dart API DL and the pool internals stay local, so on Linux a
  same-named symbol from another library in the process can no longer take over an internal call.

### Added

- README: shipping with `dart build cli` through the opt-in `slingshot_postgres_assets` companion, which needs
  `slingshot` 1.0.5 or later.

No API or ABI version change (still `MAJOR 2 / MINOR 6`). The native library in `lib/_native/` is rebuilt for all
four platforms.

## 0.1.8

### Fixed

- A multi-statement string sent without parameters no longer stalls the isolate. The native worker used to report
  the query done as soon as the first result was complete; when a later statement's output was large (64 KB was
  enough), the first result arrived early and the Dart side waited for the rest on the isolate's thread, stopping
  its event loop for as long as the slowest statement ran. The worker now drains every result first, and the
  query `timeout` covers that wait, which it used to miss.
- `COPY ... TO STDOUT` / `FROM STDIN`, which this package does not support, fails with `ConnectionLostException`,
  timeout or not: the connection is reset at once, so the backend does not linger in COPY holding its locks, and
  the session (an open transaction included) is gone. The reconnect has its own budget (5 s), outside the query
  `timeout`, as when a link drops. It used to spin forever while the results were drained.

No API or ABI change. The native library in `lib/_native/` is rebuilt for all four platforms: this is the first
release since 0.1.0 that changes it.

## 0.1.7

### Fixed

- Reading a cell from a `PostgresResultRow` after `PostgresResultSet.release()` throws a `StateError`, as do
  `row()` and `rows`. It used to read the freed `PGresult`: in practice a silent `null`, indistinguishable from
  SQL NULL, though nothing guaranteed even that. Metadata (`columnNames`, `rowCount`, `typeOf`) stays readable,
  and `toString()` on a released row no longer touches the result.
- A type without a decoder (`int4[]`, `inet`, ...), and text-mode `bytea` outside the hex format
  (`bytea_output = 'escape'`), return their raw bytes as an owned `Uint8List` copy. They used to return a view into
  the `PGresult`: a view kept past `release()` could show bytes of a later query on the same isolate.

No API or ABI change; the native library is the one shipped since 0.1.0.

## 0.1.6

Documentation only: README rewritten, shorter pubspec description. No API or ABI change.

## 0.1.5

First release on pub.dev. Depends on `slingshot` (the contract package, formerly `slingshot_core`) from pub.dev,
`^1.0.3`, instead of by `git`. No API or ABI change; the native library is the one shipped since 0.1.0. An app
that installs this version from pub.dev must not also take `orbiter_postgres` 0.1.4 or older by `git`, which
brings the connector by `git`: use `orbiter_postgres` 0.1.5 or newer.

## 0.1.4

Renamed from `dart_db_connector_postgres` to `slingshot_postgres`; the repository moved with it. No API change: only the package
name, the library import (`package:slingshot_postgres/slingshot_postgres.dart`) and the dependency key change. Depends on `slingshot_core`, the
renamed contract package.

The environment variable `DART_DB_CONNECTOR_NATIVE_LIB_PATH`, which overrides where the native library is
loaded from, keeps its name: renaming it would change behavior.

## 0.1.3

Consumed by `git` reference to the tag `v0.1.3`. Native ABI `2.6`, same native library as `0.1.0`.

### Added

- Full-text search types decode as `String`: `tsvector` (OID 3614), `tsquery` (3615) and `regconfig` (3734), and
  `typeOf` reports `PostgresType.text`. Text results return the server's text form; binary results rebuild the same
  text from the binary structure, so both formats agree (`'a':1A 'b'`, `'jo':* & 'sil':*`). The exception is
  `regconfig` in binary results, which carries only the configuration OID and decodes to it as a decimal `String`
  (`'3748'` for `simple`); text results return the name. `PostgresOid` gains `tsvector`, `tsquery` and `regconfig`.
  These columns used to come back as raw bytes (`Uint8List`); a `::text` cast in the query keeps working.

### Tests

- `full_text_search_test.dart`: a generated `tsvector` column with a GIN index, queried with
  `to_tsquery('simple', $1)` and `Param.text`, ranked with `ts_rank`, through `withTransaction`, in both result
  formats; the GIN index serves the parameterised predicate.

## 0.1.2

Consumed by `git` reference to the tag `v0.1.2`. Native ABI `2.6`, same native library as `0.1.0`.

### Added

- `PostgresConnectionPool.takeAcquireStats()` returns a `PoolAcquireStats` with what `acquire()` saw since the
  previous call (connections handed out, total and maximum wait in microseconds, largest waiter queue on arrival,
  and `acquire()` calls that hit `acquireTimeout`) and resets it. It covers every path that borrows a connection,
  `withTransaction` and `PostgresUnitOfWork` included. Counted only with `PoolConfig.instrumentationEnabled`;
  otherwise all zero. Per pool, so per isolate. A timed-out call counts only in `timeouts`.

### Tests

- `tls_integration_test.dart` reads the certificates only from `TLS_PG_CERTS`; it no longer defaults to a
  directory outside the package, and its skip message says what the directory must contain.

## 0.1.1

Consumed by `git` reference to the tag `v0.1.1`. Native ABI `2.6`, same native library as `0.1.0`.

### Fixed

- `name` (OID 19) and `"char"` (OID 18) columns now decode as `String` in both text and binary results,
  and `typeOf` reports `PostgresType.text` for them. They used to come back as raw bytes, which hit every
  catalog query (`pg_class.relname`, `pg_roles.rolname`, `pg_class.relkind`). A `"char"` byte with the high
  bit set reads as `\ooo` in both formats, as the server renders it in text mode since PostgreSQL 15. Code
  that worked around it with `::text` keeps working.
- `execute` with several statements in one string (no parameters, text results, so the simple query protocol)
  now throws `QueryFailedException` with the server message when any statement fails, not only the first.
  An error from the second statement on used to be dropped: inside a transaction it surfaced on the next query
  as "current transaction is aborted"; outside one, the whole string was rolled back and `execute` returned
  normally. On success the result of the first statement is still the one returned.

### Documentation

- README: "Local PostgreSQL with TLS", the points where a local `verify-full` setup usually goes wrong (SAN, server
  key ownership, `pg_hba.conf`, client certificates per role, client key mode, CI).
- `example/05_tls.dart` and `example/README.md` no longer point to a directory that is not part of this
  repository; the certificates directory is now a required argument.

## 0.1.0

First public release, consumed by `git` reference to the tag `v0.1.0`. Native ABI `2.6`.

### Included

- Native connection pool (`PostgresConnectionPool`, `PoolConfig`): one libpq connection per native thread,
  completions through Dart native ports, acquire timeout, optional instrumentation, graceful `close()` that
  waits for borrowed connections.
- Reconnection of a pooled connection whose link to the server was lost.
- Session reset when a connection returns to the pool (`sessionResetQuery`, default `DISCARD ALL`), with a
  rollback first for a connection returned inside a transaction; or deferred to the first statement of the next
  borrow (`deferSessionReset`, opt-in).
- Transactions: `withTransaction`, `withTransactionOn`, `withPipelinedTransaction`,
  `withTransactionInstrumented`; `withPostgresConnection` for autocommit work. The `BEGIN` of a transaction is
  deferred and sent together with its first statement.
- `PostgresUnitOfWork` and `PostgresRepository<T, K>` over the contracts of `dart_db_connector_core` 1.0.1.
- Extended Query protocol with typed parameters (`Param`), text and binary result decoding, `numeric` as
  `PostgresNumeric`, in-place reads through `PostgresResultSet` / `PostgresResultRow`.
- TLS through any libpq parameter, or `PostgresConnInfo` with an explicit `SslMode`; libpq's startup error
  message in `NativePoolStartupException`; credentials masked in every exception.
- Pre-built native library for `linux-x64`, `linux-arm64`, `macos-x64` and `macos-arm64` in `lib/_native/`.

### ABI history (MAJOR 2)

| MINOR | Adds |
|---|---|
| 0 | Native thread-per-connection pool: `pool_create`, `pool_acquire`, `pool_release`, `pool_submit_query`, `pool_submit_pipeline`, `pool_cancel`, `pool_destroy` |
| 1 | `pool_submit_query_params`: Extended Query protocol with bound parameters |
| 2 | Several reads in one round trip |
| 3 | Reconnection policy for a lost link |
| 4 | libpq's message for a failed `pool_create` |
| 5 | A statement prefix (the deferred `BEGIN`) in the same Extended pipeline |
| 6 | N statement prefixes under one Sync, and the transaction status without a round trip |
