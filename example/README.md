# slingshot_postgres — Examples

Runnable demos of the public API. Each file is self-contained; read in
order or jump to the pattern you need.

## Prerequisites

- Postgres reachable at `localhost:5432`, database `teste`, user `postgres`, password `123`. Adjust the `_connInfo` constant at the top of each file if your setup differs.
- Native library `libnative_db.{dylib,so}` available where the resolver looks (see "Native library" in the package README).

## Reading order

| # | File | What it shows |
|--:|------|---------------|
| 0 | `main.dart` | Smallest possible end-to-end: open pool → run one SELECT inside a transaction → close. Pub.dev's primary demo. |
| 1 | `01_simple_query.dart` | `ResultSet` metadata inspection (column names, OIDs, [PostgresType]) and typed value access (`getInt`, `getString`, `getDateTime`). |
| 2 | `02_transaction.dart` | `withTransaction` + `PostgresRepository`-based CRUD + rollback-on-exception. Uses the `produto` entity defined in `produto.dart`. |
| 3 | `03_pipeline_oltp.dart` | Bulk INSERT via `withPipelinedTransaction` — N statements in a single network round-trip. **Experimental:** rows are discarded. |
| 4 | `04_diagnostics.dart` | Per-transaction timings via `withTransactionInstrumented` + `TxDiagnostics`. Requires `PoolConfig.instrumentationEnabled = true`. **Experimental.** |
| 5 | `05_tls.dart` | TLS with `verify-full` and a client certificate, built with `PostgresConnInfo` / `SslMode`. Needs a PostgreSQL with TLS; see "Local PostgreSQL with TLS" in the package README. |
| 6 | `06_shelf_server.dart` | An HTTP server with `shelf`: one pool, reads in autocommit, writes in a transaction. Reads `DATABASE_URL`. |
| 7 | `07_dart_frog_server.dart` | The same with Dart Frog: the pool injected with `provider`. |

## Running

```bash
dart pub get
dart run example/main.dart
dart run example/01_simple_query.dart
dart run example/02_transaction.dart
dart run example/03_pipeline_oltp.dart
dart run example/04_diagnostics.dart
dart run example/05_tls.dart <certs-dir>
dart run example/06_shelf_server.dart        # listens on :8080, Ctrl+C to stop
dart run example/07_dart_frog_server.dart    # same port, one at a time
```

Each example creates the tables it needs (`produto`, `evento`, `counter`) with `DROP TABLE IF EXISTS` first, so they are idempotent. The two servers keep their tables (`shelf_item`, `frog_item`) between runs.

Coming from the `postgres` package? See [the migration guide](../doc/migrating_from_postgres.md).

## Supporting files

- `produto.dart` — sample entity used by `02_transaction.dart`.
- `produto_repository.dart` — concrete `PostgresRepository<Produto, int>` for the same example.

## What's NOT in the examples

- **Bound parameters** — supported: pass `params: [Param.int4(1), Param.text('a')]` to `execute` with `$1`, `$2` in the SQL. Always bind values that come from users. See "API in detail" in the package README.
- **LISTEN-NOTIFY / replication** — out of scope for v1.
