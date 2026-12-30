/// native_pool.h — Native thread/conn pool (thread-per-conn).
///
/// Added in ABI MAJOR 2 as the runtime infrastructure.
/// Each pool owns N PGconn* and N pthread workers in a
/// 1:1 mapping; each worker drains the single pending slot of its conn
/// via libpq blocking (`PQsendQuery` + `poll`/`PQconsumeInput`/
/// `PQisBusy` loop) and notifies Dart via `Dart_PostCObject_DL`.
///
/// Ownership rules:
///   * `native_pool_t*` is owned by the Dart side; `pool_destroy`
///     blocks until all workers exit and `PQfinish` was called on
///     every conn.
///   * `native_conn_t*` is borrowed from the pool between
///     `pool_acquire` and `pool_release`. After `pool_release` the
///     handle MUST NOT be dereferenced by Dart.
///   * `PGresult*` returned by `poll_result(native_conn_t*)` is
///     caller-owned; release via `clear_result` (declared in
///     `native_db.h`).
///
/// Both `native_pool_t` and `native_conn_t` are opaque to Dart; the
/// Dart binding sees `Pointer<Void>` only.

#ifndef NATIVE_POOL_H
#define NATIVE_POOL_H

#include <stdint.h>
#include <libpq-fe.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque pool handle. Internal layout in `native_pool.c`.
typedef struct native_pool native_pool_t;

/// Opaque per-connection handle. Internal layout in `native_pool.c`.
/// Each instance owns exactly one `PGconn*` and exactly one worker
/// pthread; the two are bound for the entire pool lifetime.
typedef struct native_conn native_conn_t;

/// ── Worker port codes ────────────────────────────────────────────
///
/// Every `pool_submit_*` delivers exactly one of these as an int64 on
/// `port_id`. This is the single normative list; before ABI MINOR 3
/// the contract was spelled out twice, in prose, in this header and in
/// `native_pool_worker.c`, and the two spellings had drifted.
///
/// A caller MUST treat an unknown code as a failure, never as success.
/// The Dart side of this contract is `WorkerPortCode` in
/// `lib/src/native/postgres_native_pool.dart`; a `.dylib` newer than
/// the Dart package can post a code the package has never heard of,
/// and the ABI version check does NOT protect that direction (the
/// shared policy accepts `linked MINOR >= expected MINOR` silently —
/// `slingshot/lib/src/native/abi_check_protocol.dart`).
/// The protection is code, not version.
#define WORKER_PORT_OK        ((int64_t)1)
/// Results are available; drain via `poll_result`.

#define WORKER_PORT_ABORTED   ((int64_t)2)
/// Dispatch error, wall-clock timeout, or shutdown. `PQcancel` was
/// issued and returned. **The connection is still usable** — this is the ordinary
/// failure of one query, not of the link. A statement libpq may have left partly
/// queued is not this: see `WORKER_PORT_CONN_LOST`.

#define WORKER_PORT_CONN_LOST ((int64_t)3)
/// ABI MINOR 3 (2026-09-11) — additive. The session is gone: the link to
/// the server died (`PQstatus(conn) == CONNECTION_BAD`), or (since
/// 2026-11-16) the worker gave the session up with the link still up,
/// because the statement could not be ended cleanly (the deadline hit
/// before it was fully sent, the server did not end it within the cancel
/// grace window, a read failed, or a pipeline or a parameterised statement
/// could not be queued in full). A
/// session is also given up when its cancel request has not returned after
/// 5 s, or when the `ROLLBACK` of a failed pipeline does not finish in that
/// window: if the job had already posted, the next job on the same borrow
/// posts this code without running. In both cases the statement's outcome
/// is unknown and any open transaction is gone. Distinguished from
/// `WORKER_PORT_ABORTED` because the two need different handling: a
/// timeout leaves the session intact, a lost connection destroys it,
/// and before MINOR 3 both arrived as `2`, so a dead link was
/// indistinguishable from a slow query.
///
/// The worker has already attempted a sliced reconnect
/// (`PQresetStart`/`PQresetPoll` driven by the worker's own `poll()`
/// loop, whose waits notice the shutdown of `pool_destroy`). The slot's
/// health is recorded either way.
///
/// **The submitted query is lost and is NOT retried**, by design: the
/// protocol cannot tell "the dispatch never reached the server" from
/// "the server ran it and the reply was lost", so an automatic retry
/// would duplicate writes. Any transaction open on this conn is
/// poisoned — the driver offers "nothing was committed", not "it was
/// undone".

/// Creates a pool of `max_size` connections.
///
/// Spawns `max_size` PGconn via `PQconnectdb(conninfo)` and one
/// worker pthread per conn. Returns NULL if any conn fails to
/// open or any thread fails to spawn (partial state is rolled back
/// before returning).
///
/// Parameters:
///   * `conninfo`           libpq connection string, copied internally.
///   * `min_size`           reserved for future use (warm-up policy);
///                          currently the pool always allocates
///                          `max_size` conns up-front.
///   * `max_size`           must be ≥ 1.
///   * `acquire_timeout_ms` default deadline for `pool_acquire`
///                          callers passing `0`. `0` here means
///                          "no default" (callers MUST pass an
///                          explicit timeout).
///
/// Failure modes printed to stderr (consistent with `connect_db`).
/// Equivalent to `pool_create_with_error(..., NULL, 0)`.
native_pool_t* pool_create(
    const char* conninfo,
    int32_t min_size,
    int32_t max_size,
    int64_t acquire_timeout_ms
);

/// ABI MINOR 4 (2026-10-04). Same as `pool_create`, but on failure the
/// reason is written to `err_buf` instead of stderr: the libpq message of
/// the connection that failed (`PQerrorMessage`, e.g. a TLS "certificate
/// verify failed" or "connection requires a valid client certificate"),
/// or "invalid arguments". Truncated to `err_len` bytes and always
/// NUL-terminated; on success `err_buf[0]` is `'\0'`. `err_buf` may be
/// NULL (then this is exactly `pool_create`). The buffer belongs to the
/// caller, so concurrent pool creations do not share any error state.
native_pool_t* pool_create_with_error(
    const char* conninfo,
    int32_t min_size,
    int32_t max_size,
    int64_t acquire_timeout_ms,
    char* err_buf,
    int32_t err_len
);

/// Blocks until a free `native_conn_t*` is available or
/// `timeout_ms` elapses.
///
/// `timeout_ms`:
///   * `0`   → use the pool's default `acquire_timeout_ms`. If the
///             pool default is also 0 the call returns NULL
///             immediately when nothing is free (non-blocking probe).
///   * `>0`  → wait up to that many milliseconds.
///   * `<0`  → wait indefinitely.
///
/// Returns NULL on timeout. The returned handle is checked out and
/// MUST be returned via `pool_release` exactly once.
native_conn_t* pool_acquire(native_pool_t* pool, int64_t timeout_ms);

/// Returns a `native_conn_t*` to the pool. No-op if `conn` is NULL.
/// Idempotency is NOT guaranteed; double-release is a programmer
/// error and may corrupt the pool's free-list.
void pool_release(native_pool_t* pool, native_conn_t* conn);

/// Submits a single SQL statement to `conn`'s worker thread.
///
/// Non-blocking. The worker wakes up, executes the query via libpq
/// (`PQsendQuery` + `poll`/`PQconsumeInput`/`PQisBusy` loop) and
/// posts to `port_id` one of the codes in "Worker port codes" below.
///
/// `sql` may hold several statements (Simple Query Protocol). The
/// worker drains EVERY result before posting int64=1, so the caller's
/// `poll_result` never waits on the network. It keeps only what the
/// caller reads: `poll_result` yields the first result, then the first
/// error result after it if there is one, then NULL. Other trailing
/// results are cleared on arrival, keeping the worker's peak memory at
/// the head plus one result. Until 2026-11-04 the worker posted as soon
/// as the first result was complete, and the caller drained the rest
/// with a blocking `PQgetResult`.
///
/// Returns 1 once the statement is handed to the worker, 0 if nothing was
/// queued: invalid argument, `conn` already has a pending query (slot
/// occupied) or is shutting down, or an allocation failed. The worker sends
/// the statement later; a failed `PQsendQuery` is reported on the port, as
/// aborted.
///
/// `timeout_ms` (covers every result, not just the first):
///   * `0` → no timeout (block forever on the libpq side).
///   * `>0` → after that many ms the worker calls `PQcancel(conn)`
///            and posts int64=2, or int64=3 when the session could not be
///            kept (a server that stopped answering adds up to 5 s for the
///            cancel and 5 s for the reconnect to the timeout).
int pool_submit_query(
    native_conn_t* conn,
    const char* sql,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 9 — the first failed statement of the last
/// `pool_submit_pipeline` on `conn`, or NULL. Call it after the port
/// reported OK and before the next submit. The caller owns the result and
/// releases it with `clear_result`. `index_out` receives the statement's
/// position; an error raised at the Sync reports the last one.
PGresult* pool_take_pipeline_error(native_conn_t* conn, int32_t* index_out);

/// Submits N statements in libpq pipeline mode to `conn`'s worker.
///
/// Same delivery contract as `pool_submit_query`. The worker enters
/// pipeline mode (`PQenterPipelineMode`), sends every statement via
/// `PQsendQueryParams` (parameterless, text format), syncs
/// (`PQpipelineSync`), drains every PGresult up to the Sync, keeping the
/// first error (`pool_take_pipeline_error`), and exits pipeline mode.
///
/// Returns 1 once the statements are handed to the worker, 0 if nothing was
/// queued: invalid argument, slot occupied, the connection is shutting down,
/// or an allocation failed. The worker builds the pipeline and reports its
/// failures on `port_id`. A statement or the Sync that libpq fails to queue
/// gives the session up (`WORKER_PORT_CONN_LOST`), so that nothing left
/// behind runs with a later call.
///
/// Limitations (inherited from libpq):
///   * SQL statements run with the extended protocol — simple
///     protocol queries (e.g. multi-statement strings) are rejected.
///   * If statement N fails, statements N+1..M arrive as
///     `PGRES_PIPELINE_ABORTED`.
///   * `pool_cancel` aborts the whole pipeline.
int pool_submit_pipeline(
    native_conn_t* conn,
    const char* const* queries,
    int32_t query_count,
    int64_t port_id,
    int64_t timeout_ms
);

/// Submits a single SQL statement with parameters via the Postgres
/// Extended Query Protocol (libpq `PQsendQueryParams`).
///
/// ABI MINOR 1 (2026-05-23) — additive, non-breaking. The legacy
/// `pool_submit_query` (Simple Query Protocol) remains valid and is
/// the right choice when zero params and text-only results are
/// acceptable.
///
/// Parameters:
///   * `sql`            — SQL with `$1`, `$2`, … placeholders. Owned
///                        by the caller; the worker dup-copies before
///                        returning.
///   * `n_params`       — count of bindings (0 ⇒ equivalent to
///                        `PQsendQuery` but using the extended
///                        protocol; result_format still honored).
///   * `param_types`    — Oid array, length `n_params`. Pass 0 to let
///                        the server infer. Owned by caller; copied.
///   * `param_values`   — array of pointers to byte buffers, length
///                        `n_params`. For text format, each buffer is
///                        a null-terminated UTF-8 string; for binary,
///                        it is `param_lengths[i]` raw bytes. NULL
///                        values must be passed as `NULL` (server
///                        treats as SQL NULL). Owned by caller; the
///                        worker dup-copies each buffer.
///   * `param_lengths`  — array of byte lengths, length `n_params`.
///                        Ignored when `param_formats[i] == 0` (text);
///                        required when `param_formats[i] == 1`
///                        (binary).
///   * `param_formats`  — array of format codes, length `n_params`.
///                        `0` = text (default), `1` = binary.
///   * `result_format`  — `0` = result in text format (compatible with
///                        the existing text-mode decoder); `1` = binary
///                        (caller is responsible for binary decoding).
///   * `port_id`        — same delivery contract as `pool_submit_query`.
///   * `timeout_ms`     — same semantics as `pool_submit_query`.
///
/// Returns 1 once the statement is handed to the worker, 0 if nothing was
/// queued: invalid argument, slot occupied, the connection is shutting down,
/// or an allocation failed. The worker calls `PQsendQueryParams` and reports
/// its failure on `port_id`: the session is given up (code 3), because part of
/// the request may be left in libpq's buffer.
///
/// SECURITY: This is the **recommended** entry point for any SQL where
/// values come from outside the program. Unlike `pool_submit_query`,
/// the values travel separately from the SQL text — impossible to
/// inject SQL through bound parameters.
int pool_submit_query_params(
    native_conn_t* conn,
    const char* sql,
    int32_t n_params,
    const int32_t* param_types,
    const char* const* param_values,
    const int* param_lengths,
    const int* param_formats,
    int result_format,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 5 — `pool_submit_query_params` preceded by `prefix_sql`
/// in the same round-trip.
///
/// The worker enters libpq pipeline mode, sends `prefix_sql` (zero
/// params, text result) and then `sql` with its bindings, and closes
/// both with ONE `PQpipelineSync`. It drains every result up to the
/// `PGRES_PIPELINE_SYNC` marker into the per-conn chain (the same chain
/// `pool_submit_multi_read` uses), discards the marker and leaves
/// pipeline mode before posting. The caller then pulls, via
/// `poll_result`: the prefix's result first, then the query's result(s).
///
/// Built for the deferred `BEGIN` of a transaction whose first
/// statement carries parameters: the Extended protocol cannot take a
/// `BEGIN;` text prefix, so before MINOR 5 that `BEGIN` cost a round
/// trip of its own.
///
/// `prefix_sql` must be ONE statement without parameters — pipeline
/// mode does not accept a multi-statement simple query. All other
/// parameters and the return value are exactly those of
/// `pool_submit_query_params`.
///
/// Error semantics (server-side, per the pipeline protocol):
///   * prefix fails → its result is an error and the query's result is
///     `PGRES_PIPELINE_ABORTED` (11); the query never runs.
///   * query fails → prefix result OK, query result an error. An
///     explicit transaction opened by the prefix stays open and aborted;
///     as in `pool_submit_pipeline`, the worker does NOT roll it back —
///     the transaction belongs to the caller.
///   * timeout → the worker cancels and keeps draining to the Sync
///     marker (bounded grace) so the conn never stays in pipeline mode,
///     then posts `WORKER_PORT_ABORTED`.
///   * a statement or the Sync that libpq fails to queue → no Sync goes
///     after what is already queued: the session is given up
///     (`WORKER_PORT_CONN_LOST`). The same holds for the prefixed and
///     cached submits below whenever they go in a pipeline.
int pool_submit_query_params_prefixed(
    native_conn_t* conn,
    const char* prefix_sql,
    const char* sql,
    int32_t n_params,
    const int32_t* param_types,
    const char* const* param_values,
    const int* param_lengths,
    const int* param_formats,
    int result_format,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 6 — `pool_submit_query_params_prefixed` with `n_prefix`
/// prefix statements instead of one.
///
/// The worker sends `prefix_sqls[0..n_prefix-1]` (each ONE statement,
/// zero params, text result) and then `sql` with its bindings, all in
/// one pipeline closed by ONE `PQpipelineSync`. The caller pulls, via
/// `poll_result`, one result per prefix in order, then the query's.
///
/// Built for the deferred pool session reset: `BEGIN`, the decomposed
/// `DISCARD ALL` statements and `COMMIT` (plus an optional deferred
/// `BEGIN` of the caller's own transaction) ride the same round-trip
/// as the first query of the next acquisition.
///
/// `n_prefix` must be >= 1 and every entry non-NULL; returns 0
/// otherwise. Error semantics follow MINOR 5: the first failing
/// statement aborts every later one in the pipeline
/// (`PGRES_PIPELINE_ABORTED`); an explicit transaction a prefix opened
/// stays open (aborted) and belongs to the caller.
int pool_submit_query_params_prefixed_n(
    native_conn_t* conn,
    const char* const* prefix_sqls,
    int32_t n_prefix,
    const char* sql,
    int32_t n_params,
    const int32_t* param_types,
    const char* const* param_values,
    const int* param_lengths,
    const int* param_formats,
    int result_format,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 7 — sets the capacity of the per-connection cache of
/// server-side prepared statements used by `pool_submit_query_cached`.
///
/// 0 (the initial value) disables the cache; negative values count as 0.
/// Every worker reads the value at the start of its next cached job, so a
/// change applies lazily, connection by connection; shrinking evicts the
/// least-recently-used entries, whose statements are closed on the server
/// on a later job of `pool_submit_query_cached` (at 0 too: that job runs
/// unnamed and closes what is left). Thread-safe. No-op on NULL.
void pool_set_statement_cache_capacity(native_pool_t* pool, int32_t capacity);

/// Most texts `pool_set_named_prefixes` accepts.
#define POOL_MAX_NAMED_PREFIXES 16

/// ABI MINOR 10 — registers parameterless statements that the worker sends
/// as named prepared statements whenever one of them arrives as a prefix
/// (byte-equal text) of `pool_submit_query_params_prefixed_n`,
/// `pool_submit_query_cached` or `pool_submit_batch`.
///
/// The worker prepares text `i` as `_rp<token>_<generation>_<i>` the first time it
/// sends it on a session (`Parse` in the same pipeline, its result consumed
/// by the worker), then sends only `Bind`/`Execute`. The caller still sees
/// one result per prefix. The worker forgets what it prepared when the
/// session is reset, and when a named prefix fails; in both cases the next
/// preparation uses a new generation, so it never collides with a name that
/// may still exist on the server. A caller that deallocates the session's
/// statements (`DEALLOCATE ALL`, `DISCARD ALL`) gets that prefix's error
/// (SQLSTATE 26000) once.
///
/// The match is by text, wherever the prefix stands: register only texts
/// that are never also sent as prefixes for another purpose (the connector
/// keeps `BEGIN`/`COMMIT` out, since a transaction's fused `BEGIN` is the
/// same text). A text repeated within one job is parsed once.
///
/// Copies the texts. Call once, before the first submit; the list is read
/// without a lock afterwards. Returns 0, or -1 on NULL arguments, `n`
/// outside 1..POOL_MAX_NAMED_PREFIXES, a NULL text, a second call or an
/// allocation failure.
int32_t pool_set_named_prefixes(native_pool_t* pool,
                                const char* const* sqls,
                                int32_t n);

/// ABI MINOR 7 — `pool_submit_query_params_prefixed_n` (with `n_prefix`
/// allowed to be 0) whose query goes through the connection's cache of
/// prepared statements.
///
/// The worker keys the cache by `sql` plus `param_types` (a statement
/// fixes its parameter types when prepared):
///   * hit  — `PQsendQueryPrepared` with the cached name;
///   * miss — `PQsendPrepare` with a fresh name `_ss<token>_<n>` and then
///            `PQsendQueryPrepared`;
/// both in a libpq pipeline after the prefixes, under one Sync: no extra
/// round-trip, and a timeout cancels and drains to the Sync as in
/// `pool_submit_query_params_prefixed_n`. The entry is kept only once the
/// server confirmed the Prepare.
/// Statements evicted from a full cache (least recently used first) are
/// closed on the server at the start of a later job: `PQsendClosePrepared`
/// when built against libpq >= 17 and running with one; else `DEALLOCATE`, in
/// the same pipeline on an idle connection, or in a round-trip of its own
/// under a savepoint inside the caller's transaction. Nothing is closed
/// while the transaction is aborted; that waits for a later job.
///
/// Delivery is the one of `pool_submit_query_params_prefixed_n`: the
/// caller pulls, via `poll_result`, one result per prefix in order, then
/// the query's. Prepare/Close results never reach the caller; when the
/// Prepare itself fails (e.g. a syntax error), its error result takes the
/// query's place.
///
/// Stale statements: when the query fails with SQLSTATE 26000 (the
/// statement no longer exists, e.g. after `DEALLOCATE ALL`) or with the
/// 0A000 of the plan cache (`cached plan must not change result type`,
/// after a schema change; matched by its source function, not any 0A000),
/// the entry is dropped. If the connection is then outside a
/// transaction, the worker re-prepares and runs the query ONCE more and
/// hands back that result instead. Inside a transaction the error
/// already aborted it, so it is handed back as is and the caller rolls
/// back; the next use of that SQL prepares afresh. A Prepare refused
/// with 42P05 (the name was taken by the caller's own `PREPARE`) is
/// retried once with the next name under the same rule.
///
/// The cache lives on the server session: it is dropped whenever the
/// worker reconnects the slot. A session reset that deallocates
/// statements (`DISCARD ALL`) makes every entry stale; pair the cache
/// with a reset that preserves them.
///
/// With the capacity at 0 (and nothing left to close) this behaves exactly
/// like `pool_submit_query_params` (n_prefix 0) or
/// `pool_submit_query_params_prefixed_n`. Returns 1 on dispatch success,
/// 0 if the slot is occupied, an argument is invalid or an allocation
/// failed.
int pool_submit_query_cached(
    native_conn_t* conn,
    const char* const* prefix_sqls,
    int32_t n_prefix,
    const char* sql,
    int32_t n_params,
    const int32_t* param_types,
    const char* const* param_values,
    const int* param_lengths,
    const int* param_formats,
    int result_format,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 8 — `n_queries` Extended queries, each with its own
/// parameters, in ONE libpq pipeline under ONE Sync, after the optional
/// prefixes (each one statement, no params): one round-trip for several
/// independent reads.
///
/// Parameters are flat: query i takes the next `n_params[i]` entries of
/// `param_types`/`param_values`/`param_lengths`/`param_formats`, in query
/// order (the arrays hold the sum of `n_params`). One `result_format` for
/// every query. With `cached` != 0 and the statement cache on
/// (`pool_set_statement_cache_capacity`), every query goes through it,
/// exactly as `pool_submit_query_cached` does for one: prepared on a miss in
/// the same pipeline, closed when evicted, re-prepared on a stale statement.
/// Otherwise every query is sent unnamed.
///
/// Delivery: via `poll_result`, one result per prefix, then one per query,
/// in order. The first failing statement aborts every later one
/// (`PGRES_PIPELINE_ABORTED`); when a Prepare fails, its error takes its
/// query's place. No ROLLBACK here: a transaction the caller (or a prefix)
/// opened stays open, aborted on error, and belongs to the caller. A stale
/// cached statement outside a transaction re-runs the whole batch once
/// (without the prefixes, which already ran): outside an explicit
/// transaction the pipeline runs as one implicit transaction, which the
/// error rolled back. A timeout cancels and drains to the Sync; a batch
/// that cannot be ended cleanly gives the session up (port code 3).
///
/// Returns 1 on dispatch success, 0 if the slot is occupied, an argument
/// is invalid (`n_queries` < 1, a NULL statement, a negative count) or an
/// allocation failed.
int pool_submit_batch(
    native_conn_t* conn,
    const char* const* prefix_sqls,
    int32_t n_prefix,
    int32_t n_queries,
    const char* const* sqls,
    const int32_t* n_params,
    const int32_t* param_types,
    const char* const* param_values,
    const int* param_lengths,
    const int* param_formats,
    int result_format,
    int32_t cached,
    int64_t port_id,
    int64_t timeout_ms
);

/// ABI MINOR 6 — the connection's `PQtransactionStatus`:
/// 0 IDLE, 1 ACTIVE, 2 INTRANS, 3 INERROR, 4 UNKNOWN (also for NULL).
///
/// libpq tracks it from the last ReadyForQuery, so the call costs no
/// round-trip. Call it only while no query is in flight on `conn` (the
/// same rule as `poll_result`): the pool reads it on release to roll
/// back a connection returned inside a transaction.
int pool_conn_transaction_status(native_conn_t* conn);

/// Submits N read statements to `conn`'s worker to run in a single
/// network round-trip via the Simple Query Protocol (the statements
/// are joined with `;` and dispatched with one `PQsendQuery`), and
/// **preserves** the N result sets instead of discarding them.
///
/// ABI MINOR 2 (2026-07-28) — additive, non-breaking. This is the
/// Postgres materialisation of the multi-read lever already
/// shipped for MySQL/SQLite. Unlike `pool_submit_pipeline` (which
/// keeps only the first error, for bulk DML), the worker here
/// drains ALL results into a per-conn FIFO chain BEFORE posting the
/// notification, then `poll_result` dequeues them in statement order.
/// Draining fully on the worker side keeps the Dart isolate off any
/// blocking `PQgetResult`.
///
/// Same delivery contract as `pool_submit_query`:
///   * int64 = 1 → results available; caller drains via `poll_result`
///                 exactly `query_count` times (in order). A statement
///                 that errored surfaces as an error PGresult in the
///                 chain (check via `get_result_status`) — the implicit
///                 transaction aborts and later statements are skipped
///                 by the server, so the chain may be shorter than N.
///   * int64 = 2 → dispatch error, timeout, or shutdown; worker issued
///                 `PQcancel`. Any partial chain is freed.
///   * int64 = 3 → connection lost (ABI MINOR 3). Any partial chain is
///                 freed; see `WORKER_PORT_CONN_LOST` above.
///
/// Returns 1 on dispatch success, 0 if the slot is occupied,
/// `query_count <= 0`, or an allocation failed.
///
/// SECURITY: like `pool_submit_query`, the statements travel as SQL
/// text (Simple Protocol) — callers MUST synthesize them from trusted
/// input only. For untrusted values use `pool_submit_query_params`.
///
/// Semantics note: multi-statement in the Simple Protocol runs inside
/// a single implicit transaction; a mid-statement error rolls back the
/// earlier statements of the same submit.
int pool_submit_multi_read(
    native_conn_t* conn,
    const char* const* queries,
    int32_t query_count,
    int64_t port_id,
    int64_t timeout_ms
);

/// Sends a libpq `CancelRequest` for any in-flight query on `conn`.
///
/// Safe from any thread while the pool is alive (it must return before
/// `pool_destroy` is called). Returns when the server has taken the request,
/// or after 5 s: then the request is left behind, the session is given up
/// and the job in flight, or else the next one of the borrow, posts int64=3.
/// Does nothing on a conn with no job.
///
/// Dropped when the conn is reconnecting, or when another `pool_cancel` on
/// it has not returned yet. A statement submitted to a conn that has to
/// reconnect first is therefore not cancelled by a call made in that
/// interval: it still runs if the reconnect succeeds.
///
/// ABI MAJOR 2: replaces MAJOR 1 `cancel_query(PGconn*)` — the
/// parameter type changes to the pool's opaque handle to keep the
/// new API self-consistent.
void pool_cancel(native_conn_t* conn);

/// Tears the pool down.
///
/// Signals shutdown to every worker, joins all threads, calls `PQfinish` on
/// every conn, and frees the pool struct. A worker with a query in flight
/// sees the signal within 1 s and cancels it, waiting at most 5 s; the
/// workers do so side by side. The join has no deadline of its own: a
/// blocking libpq call (a host name lookup on reconnect) delays it for as
/// long as the call takes. After this returns, `pool` and every
/// `native_conn_t*` derived from it are dangling.
///
/// No-op on NULL.
void pool_destroy(native_pool_t* pool);

#ifdef __cplusplus
}
#endif

#endif /* NATIVE_POOL_H */
