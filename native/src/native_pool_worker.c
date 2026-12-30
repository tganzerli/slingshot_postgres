/// native_pool_worker.c — Body of the per-conn worker thread for
/// the pool. One worker is bound to one PGconn for the entire
/// lifetime of the pool. The worker is the ONLY thread that touches
/// `conn->pg` in libpq (satisfies libpq §32.21 thread-safety).
///
/// Reuses the `wait + PQconsumeInput + PQisBusy` pattern from
/// the deprecated `socket_watcher_thread` (now removed in MAJOR 2)
/// but with N=1 socket per worker — eliminates the O(n) fan-out
/// that motivated the refactor.

// The build asks for POSIX only, which hides
// pthread_cond_timedwait_relative_np on macOS.
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif

#include "native_pool.h"
#include "native_pool_internal.h"

#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <libpq-fe.h>

#include "dart/dart_api_dl.h"

// The codes themselves now live in `native_pool.h` as the single
// normative list (ABI MINOR 3). They were spelled out here in prose AND
// there in prose until 2026-09-11, and the two spellings had drifted:
// this file said "the connection state is undefined", the header said
// "treat the conn as suspect and close+reopen".
//
// WORKER_PORT_OK / WORKER_PORT_ABORTED / WORKER_PORT_CONN_LOST come
// from that header via native_pool_internal.h.

// Upper bound for the per-iteration socket wait so that the worker
// observes `shutdown_requested` even on queries dispatched with no
// wall-clock deadline (`timeout_ms == 0`). 1s ≈ a worst-case shutdown
// latency that keeps tests snappy while staying invisible at runtime.
#define WORKER_SHUTDOWN_POLL_MS ((int64_t)1000)

// After a query deadline expires and the worker cancels, how long it keeps
// draining for the server to end the statement before giving the slot up
// for a reset. Shared by every path (cancel_and_drain, the prefixed and the
// cached pipelines).
#define PREFIXED_CANCEL_GRACE_MS ((int64_t)5000)

// ─────────────────────────────────────────────────────────────────
// Time helpers
// ─────────────────────────────────────────────────────────────────

static void compute_deadline(struct timespec* out, int64_t timeout_ms) {
    clock_gettime(CLOCK_REALTIME, out);
    out->tv_sec  += timeout_ms / 1000;
    out->tv_nsec += (timeout_ms % 1000) * 1000000L;
    if (out->tv_nsec >= 1000000000L) {
        out->tv_sec  += 1;
        out->tv_nsec -= 1000000000L;
    }
}

static int64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

// Returns the number of milliseconds remaining until `deadline`.
// May be negative (deadline already passed).
static int64_t ms_until(const struct timespec* deadline) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    int64_t s_diff  = (int64_t)(deadline->tv_sec - now.tv_sec);
    int64_t ns_diff = (int64_t)(deadline->tv_nsec - now.tv_nsec);
    return s_diff * 1000 + ns_diff / 1000000;
}

// Returns the next socket-wait timeout in milliseconds, capped at
// WORKER_SHUTDOWN_POLL_MS so the worker still wakes up to check
// `shutdown_requested`; without a deadline the cap is the timeout.
// Returns 0 if the deadline has already expired (caller should treat
// as timeout).
static int next_wait_ms(int has_deadline, const struct timespec* deadline) {
    if (!has_deadline) return (int)WORKER_SHUTDOWN_POLL_MS;
    int64_t budget_ms = ms_until(deadline);
    if (budget_ms <= 0) return 0;
    if (budget_ms > WORKER_SHUTDOWN_POLL_MS) {
        budget_ms = WORKER_SHUTDOWN_POLL_MS;
    }
    return (int)budget_ms;
}

// Waits until `sock` is ready for `events` (POLLIN and/or POLLOUT).
// Returns > 0 when ready, 0 on timeout, < 0 on error with `errno` set.
// `revents`, when not NULL, receives what poll() reported. POLLERR and
// POLLHUP count as ready, so the next libpq call finds the error.
//
// poll(), not select(): an fd_set only holds descriptors BELOW
// FD_SETSIZE (1024). In a process with that many files or sockets open
// a connection's socket lands above it, and FD_SET() then writes past
// the set on the stack. One socket per call does not help: the limit
// is on the descriptor's value, not on how many are watched.
static int wait_socket(int sock, short events, int timeout_ms,
                       short* revents) {
    struct pollfd p = { .fd = sock, .events = events, .revents = 0 };
    int rc = poll(&p, 1, timeout_ms);
    if (rc > 0 && (p.revents & POLLNVAL)) {
        errno = EBADF;
        return -1;
    }
    if (revents != NULL) *revents = p.revents;
    return rc;
}

// Starts a new session as far as `pool_cancel` is concerned: `next` is its
// PGcancel, or NULL while there is none (the link is gone or reconnecting).
static void replace_cancel(native_conn_t* conn, PGcancel* next) {
    pthread_mutex_lock(&conn->cancel_mutex);
    PGcancel* old = conn->cancel;
    conn->cancel = next;
    conn->cancel_gen++;
    pthread_mutex_unlock(&conn->cancel_mutex);
    PQfreeCancel(old);
}

// ─────────────────────────────────────────────────────────────────
// Bounded cancel
// ─────────────────────────────────────────────────────────────────
//
// PQcancel opens a connection of its own and blocks until the server closes
// it, with no deadline: against a server that stopped answering it never
// returns. It runs on a thread of its own, which the caller waits for no
// longer than PREFIXED_CANCEL_GRACE_MS. A PGcancel is independent of the
// PGconn, so the thread touches nothing of the pool.

typedef struct {
    pthread_mutex_t mutex;
    pthread_cond_t done_cond;
    PGcancel* cancel;
    int done;       // PQcancel returned
    int abandoned;  // nobody waits any more: the thread frees `cancel`
    int refs;       // caller and thread; the last one frees the job
} cancel_job_t;

// Drops one reference. Called with `mutex` held, which it releases.
static void cancel_job_release(cancel_job_t* job) {
    int last = --job->refs == 0;
    pthread_mutex_unlock(&job->mutex);
    if (!last) return;
    pthread_cond_destroy(&job->done_cond);
    pthread_mutex_destroy(&job->mutex);
    free(job);
}

static void* cancel_job_main(void* arg) {
    cancel_job_t* job = (cancel_job_t*)arg;
    char errbuf[256];
    PQcancel(job->cancel, errbuf, sizeof(errbuf));
    pthread_mutex_lock(&job->mutex);
    job->done = 1;
    if (job->abandoned) PQfreeCancel(job->cancel);
    pthread_cond_signal(&job->done_cond);
    cancel_job_release(job);
    return NULL;
}

// A condition variable whose timed wait follows the monotonic clock. macOS
// has no condattr clock; it waits for a relative time instead.
static int cancel_cond_init(pthread_cond_t* cond) {
#ifdef __APPLE__
    return pthread_cond_init(cond, NULL);
#else
    pthread_condattr_t attr;
    if (pthread_condattr_init(&attr) != 0) return -1;
    int rc = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    if (rc == 0) rc = pthread_cond_init(cond, &attr);
    pthread_condattr_destroy(&attr);
    return rc;
#endif
}

// Starts the thread, detached. Returns NULL when it cannot.
static cancel_job_t* cancel_job_start(PGcancel* cancel) {
    cancel_job_t* job = (cancel_job_t*)calloc(1, sizeof(*job));
    if (job == NULL) return NULL;
    job->cancel = cancel;
    job->refs = 2;
    if (pthread_mutex_init(&job->mutex, NULL) != 0) {
        free(job);
        return NULL;
    }
    if (cancel_cond_init(&job->done_cond) != 0) {
        pthread_mutex_destroy(&job->mutex);
        free(job);
        return NULL;
    }
    pthread_attr_t attr;
    pthread_t thread;
    int rc = pthread_attr_init(&attr);
    if (rc == 0) {
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        rc = pthread_create(&thread, &attr, cancel_job_main, job);
        pthread_attr_destroy(&attr);
    }
    if (rc != 0) {
        pthread_cond_destroy(&job->done_cond);
        pthread_mutex_destroy(&job->mutex);
        free(job);
        return NULL;
    }
    return job;
}

int native_pool_send_cancel(PGcancel* cancel) {
    // Without a thread the request is not sent: never fall back to the
    // call that may not return.
    cancel_job_t* job = cancel_job_start(cancel);
    if (job == NULL) return 1;

    int64_t end = monotonic_ms() + PREFIXED_CANCEL_GRACE_MS;
    pthread_mutex_lock(&job->mutex);
    while (!job->done) {
        int64_t left = end - monotonic_ms();
        if (left <= 0) break;
#ifdef __APPLE__
        struct timespec wait = {left / 1000, (left % 1000) * 1000000L};
        pthread_cond_timedwait_relative_np(&job->done_cond, &job->mutex,
                                           &wait);
#else
        struct timespec until = {end / 1000, (end % 1000) * 1000000L};
        pthread_cond_timedwait(&job->done_cond, &job->mutex, &until);
#endif
        // Timed out or woken: `done` is read again above.
    }
    int done = job->done;
    job->abandoned = !done;
    cancel_job_release(job);
    return done;
}

// ─────────────────────────────────────────────────────────────────
// Dropped session
// ─────────────────────────────────────────────────────────────────
//
// A session is dropped when something sent to it may still be on its way: a
// cancel left behind, which would hit whatever runs next, or a ROLLBACK that
// did not finish. It runs nothing more; the worker reconnects and reports the
// loss once, on the job in flight or else on the next one of the borrow.

void native_pool_drop_session(native_conn_t* conn, uint32_t gen) {
    pthread_mutex_lock(&conn->cancel_mutex);
    if (gen == conn->cancel_gen) atomic_store(&conn->session_dropped, 1);
    pthread_mutex_unlock(&conn->cancel_mutex);
}

// The worker's own session: only the worker changes `cancel_gen`.
static void drop_session(native_conn_t* conn) {
    native_pool_drop_session(conn, conn->cancel_gen);
}

// Ends the session as far as `pool_cancel` is concerned, before a reset.
static void end_session(native_conn_t* conn) {
    pthread_mutex_lock(&conn->cancel_mutex);
    PGcancel* old = conn->cancel;
    conn->cancel = NULL;
    conn->cancel_gen++;
    atomic_store(&conn->session_dropped, 0);
    pthread_mutex_unlock(&conn->cancel_mutex);
    PQfreeCancel(old);
}

// True when a wait of the current job must end.
static int must_stop(native_conn_t* conn) {
    return atomic_load(&conn->shutdown_requested) ||
           atomic_load(&conn->session_dropped);
}

// Best-effort cancel of the statement running on the worker's session. When
// the request is left behind the session is dropped, which `must_stop` sees.
static void issue_cancel(native_conn_t* conn) {
    PGcancel* cancel = PQgetCancel(conn->pg);
    if (cancel == NULL) return;
    if (!native_pool_send_cancel(cancel)) {
        drop_session(conn);
        return;
    }
    PQfreeCancel(cancel);
}

// ─────────────────────────────────────────────────────────────────
// Outgoing-buffer flush
// ─────────────────────────────────────────────────────────────────
//
// Drains the non-blocking conn's send buffer the libpq way. On
// PQflush()==1 the buffer is not yet empty; instead of spinning we
// wait (poll) for the socket to become writable. We also watch for
// read-readiness: the server may be sending (e.g. a NOTICE) and libpq
// §"Asynchronous Command Processing" tells us to PQconsumeInput first,
// otherwise the write side can wedge when the peer's buffers fill.
//
// The wait honors the same query deadline and shutdown discipline as
// the result-drain loops below, reusing next_wait_ms()/issue_cancel().
// Returns WORKER_PORT_OK once the buffer is fully sent, or
// WORKER_PORT_ABORTED on timeout / shutdown / socket error. For
// timeout and shutdown issue_cancel() has already fired; any
// path-specific cleanup (result chain, pipeline mode) is the caller's
// responsibility.
static int64_t flush_outgoing(native_conn_t* conn,
                              PGconn* pg,
                              int sock,
                              int has_deadline,
                              const struct timespec* deadline) {
    while (1) {
        int f = PQflush(pg);
        if (f == 0) return WORKER_PORT_OK;       // fully sent
        if (f < 0)  return WORKER_PORT_ABORTED;  // write error

        // f == 1: buffer not yet drained — wait, don't spin.
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested)) issue_cancel(conn);
            return WORKER_PORT_ABORTED;
        }

        int wait_ms = next_wait_ms(has_deadline, deadline);
        if (wait_ms == 0) {
            // Wall-clock deadline expired while sending.
            issue_cancel(conn);
            return WORKER_PORT_ABORTED;
        }

        short got = 0;
        int rc = wait_socket(sock, POLLIN | POLLOUT, wait_ms, &got);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return WORKER_PORT_ABORTED;
        }
        if (rc == 0) {
            // Shutdown-poll tick or deadline — re-check both at top.
            continue;
        }
        if (got & ~POLLOUT) {
            // Consume server-side bytes so the peer keeps draining our
            // writes; also keeps libpq's input buffer coherent.
            if (PQconsumeInput(pg) == 0) return WORKER_PORT_ABORTED;
        }
        // Writable (or just consumed) — loop and re-try PQflush.
    }
}

// ─────────────────────────────────────────────────────────────────
// Cancel and drain after a deadline (k101)
// ─────────────────────────────────────────────────────────────────
//
// A timed-out statement must cost the statement, not the connection. libpq
// keeps a command in progress until every result of it, the cancel's error
// included, has been consumed; a path that cancelled and returned left
// that behind, every later dispatch on the slot failed, and nothing flagged
// it for reset because PQstatus stayed OK. Called only once the statement
// was fully sent (a deadline hit while waiting for results), it cancels and
// drains every remaining result for up to PREFIXED_CANCEL_GRACE_MS,
// discarding them. A deadline hit while still SENDING never comes here:
// the server would ignore a cancel for a statement it has not finished
// reading, and completing the send would run it after the caller was told
// it timed out. Those paths give the session up instead (see
// worker_classify_failure).
//
// `pipeline_syncs` > 0: the connection is in pipeline mode, where
// PQgetResult returns NULL between statements; drain until that many
// PGRES_PIPELINE_SYNC markers instead.
//
// Returns 1 when libpq is idle again. Otherwise (grace expired, shutdown,
// lost link, a COPY state) it flags the slot CONN_HEALTH_LOST and returns
// 0; worker_classify_failure then reconnects the slot and reports the
// statement as lost, so the caller's transaction is known to be gone.
// With the server unreachable the cancel is left behind after the same
// window and the session is dropped, which ends the drain at once.
static int cancel_and_drain(native_conn_t* conn, PGconn* pg, int sock,
                            int pipeline_syncs) {
    struct timespec grace;
    compute_deadline(&grace, PREFIXED_CANCEL_GRACE_MS);
    issue_cancel(conn);
    int syncs = 0;
    while (1) {
        if (must_stop(conn)) {
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            return 0;
        }
        if (PQisBusy(pg)) {
            int wait_ms = next_wait_ms(1, &grace);
            if (wait_ms == 0) {
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                return 0;
            }
            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                return 0;
            }
            if (rc == 0) continue;
            if (PQconsumeInput(pg) == 0) {
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                return 0;
            }
            continue;
        }
        PGresult* r = PQgetResult(pg);
        if (r == NULL) {
            if (pipeline_syncs == 0) return 1;
            continue;  // separator between pipelined statements
        }
        ExecStatusType st = PQresultStatus(r);
        PQclear(r);
        if (st == PGRES_COPY_OUT || st == PGRES_COPY_IN ||
            st == PGRES_COPY_BOTH) {
            // Never ends on its own (see drain_into_chain): reset instead.
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            return 0;
        }
        if (pipeline_syncs > 0 && st == PGRES_PIPELINE_SYNC &&
            ++syncs == pipeline_syncs) {
            return 1;
        }
    }
}

// ─────────────────────────────────────────────────────────────────
// Single-query execution path
// ─────────────────────────────────────────────────────────────────

// Error statuses, the same set as `PgExecStatus.isError` on the Dart
// side (lib/src/bindings/postgres_binding.dart).
static int is_error_status(ExecStatusType st) {
    return st == PGRES_FATAL_ERROR ||
           st == PGRES_BAD_RESPONSE ||
           st == PGRES_PIPELINE_ABORTED;
}

// Drains every PGresult of the dispatched query into the per-conn
// chain, calling `PQgetResult` only while `PQisBusy` is false, so the
// worker never blocks outside `poll()` and the wait stays under the
// deadline and the shutdown poll. Returns OK once `PQgetResult`
// yields NULL. On timeout/shutdown/error it cancels when appropriate,
// frees the partial chain and returns ABORTED. A COPY result resets
// the slot and returns CONN_LOST (see the branch below).
//
// `head_and_first_error`: keep only the first result and the first
// error result after it, clearing the rest on arrival. That is all the
// simple path's consumer reads, and it keeps the peak memory at the
// head plus one result instead of the sum of every result. When 0,
// every result is kept (multi-read: the caller wants all of them).
static int64_t drain_into_chain(native_conn_t* conn,
                                PGconn* pg,
                                int sock,
                                int has_deadline,
                                const struct timespec* deadline,
                                int head_and_first_error) {
    int have_head = 0;
    int head_is_error = 0;
    int have_error = 0;
    int link_lost = 0;
    while (1) {
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested)) issue_cancel(conn);
            native_pool_free_result_chain(conn);
            return WORKER_PORT_ABORTED;
        }

        if (!link_lost && PQisBusy(pg)) {
            int wait_ms = next_wait_ms(has_deadline, deadline);
            if (wait_ms == 0) {
                // Wall-clock deadline expired: cancel and drain, so the
                // slot is usable again (or flagged for reset).
                native_pool_free_result_chain(conn);
                cancel_and_drain(conn, pg, sock, 0);
                return WORKER_PORT_ABORTED;
            }

            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                native_pool_free_result_chain(conn);
                atomic_store(&conn->health, CONN_HEALTH_LOST);  // libpq busy
                return WORKER_PORT_ABORTED;
            }
            if (rc == 0) {
                // Shutdown-poll tick or deadline — re-check at top.
                continue;
            }
            if (PQconsumeInput(pg) == 0) {
                if (head_and_first_error && have_head && head_is_error &&
                    PQstatus(pg) == CONNECTION_BAD) {
                    // The link died and the head is the server's own
                    // error (e.g. the FATAL that `pg_terminate_backend`
                    // sends the session it ends): the statement did not
                    // run, so nothing would be repeated. Report the loss
                    // now and reconnect, as the COPY branch below does;
                    // posting OK would hand the caller an ordinary
                    // query error over a dead link, with the slot still
                    // marked healthy.
                    native_pool_free_result_chain(conn);
                    atomic_store(&conn->health, CONN_HEALTH_LOST);
                    native_pool_worker_reset(conn);
                    return WORKER_PORT_CONN_LOST;
                }
                if (head_and_first_error && have_head &&
                    PQstatus(pg) == CONNECTION_BAD) {
                    // The link died after the head was complete (e.g.
                    // `pg_terminate_backend(pg_backend_pid())`, or a
                    // crash before ReadyForQuery). The head's statement
                    // ran, so aborting here would report a lost
                    // connection for work the server did — a caller
                    // retrying an INSERT would run it twice. Keep the
                    // pre-2026-11-04 contract instead: post OK with the
                    // head. libpq has dropped the socket, so the pulls
                    // below return at once: its connection-error result
                    // (kept as the first trailing error), then NULL. The
                    // dead link is reported on the next exchange. Only
                    // on CONNECTION_BAD: a read failure that left the
                    // socket open (out of memory) would make those pulls
                    // block, so it aborts like any other failure.
                    link_lost = 1;
                    // No reset yet, so drop the key here: a cancel would only
                    // block connecting to a server that may be gone.
                    replace_cancel(conn, NULL);
                } else {
                    native_pool_free_result_chain(conn);
                    atomic_store(&conn->health, CONN_HEALTH_LOST);  // libpq busy
                    return WORKER_PORT_ABORTED;
                }
            }
            if (!link_lost) continue;
        }

        // Not busy → safe to pull one result without blocking.
        PGresult* r = PQgetResult(pg);
        if (r == NULL) break;  // every statement drained
        ExecStatusType st = PQresultStatus(r);
        if (st == PGRES_COPY_OUT || st == PGRES_COPY_IN ||
            st == PGRES_COPY_BOTH) {
            // COPY is not supported on these paths. In a COPY state
            // libpq hands back a fresh PGRES_COPY_* result on every
            // `PQgetResult` and never NULL, with `PQisBusy` false, so
            // this loop would spin past the deadline and hold the slot.
            // Reconnect now rather than flag the slot for later:
            // `pool_acquire` picks an unhealthy slot only when no
            // healthy one is free, so a deferred reset could leave the
            // backend in COPY, holding its locks and transaction, for
            // as long as the pool stays idle. The reset discards the
            // session, so report CONN_LOST: this query is gone and its
            // transaction is poisoned (see worker_classify_failure).
            PQclear(r);
            native_pool_free_result_chain(conn);
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            native_pool_worker_reset(conn);
            return WORKER_PORT_CONN_LOST;
        }
        if (head_and_first_error) {
            int keep = !have_head ||
                       (!have_error && is_error_status(st));
            if (!keep) {
                PQclear(r);
                continue;
            }
            if (have_head) {
                have_error = 1;
            } else {
                head_is_error = is_error_status(st);
            }
            have_head = 1;
        }
        if (!native_pool_chain_append(conn, r)) {
            PQclear(r);
            native_pool_free_result_chain(conn);
            atomic_store(&conn->health, CONN_HEALTH_LOST);  // results left behind
            return WORKER_PORT_ABORTED;
        }
        // Loop; PQisBusy re-checked before the next PQgetResult.
    }
    return WORKER_PORT_OK;
}

// The worker drains every result before posting OK, as the multi-read
// path does. It used to post as soon as the FIRST result was complete
// (`!PQisBusy`); with a multi-statement string whose later output
// overflowed the server's send buffer, the head arrived early and the
// Dart side waited for the rest in a blocking `PQgetResult` on the
// isolate's thread, outside the query deadline.
static int64_t execute_single(native_conn_t* conn,
                              const char* sql,
                              int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;

    // Defensive, as in execute_multi_read: a conn reused without
    // release must not hand stale results to this query.
    native_pool_free_result_chain(conn);

    if (PQsendQuery(pg, sql) != 1) {
        // libpq did not accept the dispatch (bad state, malformed
        // SQL at the protocol layer, etc.). Surface as ABORTED so
        // the Dart side closes + reopens.
        return WORKER_PORT_ABORTED;
    }

    // Deadline is computed BEFORE the flush so a blocked send counts
    // against the query timeout (see flush_outgoing).
    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    // Non-blocking conn: drain the send buffer without spinning.
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        // Not fully sent: give the session up rather than finish the send
        // (the statement would run after the timeout). k101.
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        return WORKER_PORT_ABORTED;
    }

    // Results sit in the chain; Dart dequeues them via `poll_result`
    // after the int64=1 notification.
    return drain_into_chain(conn, pg, sock, has_deadline, &deadline, 1);
}

// The `ROLLBACK` of a pipeline that failed, under a deadline of its own and
// without blocking. Returns 0 when it did not finish; no cancel is sent, the
// caller drops the session and the server rolls back with it.
static int bounded_rollback(native_conn_t* conn, PGconn* pg, int sock) {
    if (PQsendQuery(pg, "ROLLBACK") != 1) return 0;
    struct timespec deadline;
    compute_deadline(&deadline, PREFIXED_CANCEL_GRACE_MS);
    int flushed = 0;
    while (1) {
        if (must_stop(conn)) return 0;
        if (!flushed) {
            int f = PQflush(pg);
            if (f < 0) return 0;
            flushed = f == 0;
        }
        if (flushed && !PQisBusy(pg)) {
            PGresult* r = PQgetResult(pg);
            if (r == NULL) return 1;
            PQclear(r);
            continue;
        }
        int wait_ms = next_wait_ms(1, &deadline);
        if (wait_ms == 0) return 0;
        short events = flushed ? POLLIN : (POLLIN | POLLOUT);
        short got = 0;
        int rc = wait_socket(sock, events, wait_ms, &got);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (rc > 0 && (got & ~POLLOUT) && PQconsumeInput(pg) == 0) return 0;
    }
}

// ─────────────────────────────────────────────────────────────────
// Pipeline execution path
// ─────────────────────────────────────────────────────────────────
//
// v1 contract: the worker drains every PGresult up to the Sync and
// discards them, keeping only the first error (ABI MINOR 9).
// The Dart side receives a single int64=1 acknowledgement. Row
// data is not surfaced — same limitation as the legacy
// `start_pipeline_async` in MAJOR 1. Useful for batched DML
// where command tags are the only relevant output.

static int64_t execute_pipeline(native_conn_t* conn,
                                char** queries,
                                int32_t query_count,
                                int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;

    PQclear(conn->pipeline_error);  // an error nobody took
    conn->pipeline_error = NULL;
    // Decides at the end whose transaction an error aborted.
    const PGTransactionStatusType before = PQtransactionStatus(pg);

    if (PQenterPipelineMode(pg) == 0) return WORKER_PORT_ABORTED;

    for (int32_t i = 0; i < query_count; i++) {
        // Pipeline mode requires the extended protocol —
        // PQsendQueryParams with 0 params behaves like a
        // parameterless query under the extended protocol.
        if (PQsendQueryParams(pg, queries[i],
                              0,        // nParams
                              NULL,     // paramTypes
                              NULL,     // paramValues
                              NULL,     // paramLengths
                              NULL,     // paramFormats
                              0         // resultFormat (text)
                              ) != 1) {
            // What is already queued cannot be taken back, and the next
            // Sync on this session would commit it: give the session up.
            // Closing it may still send what is buffered; with no Sync the
            // server does not commit the implicit transaction. A COMMIT
            // already queued does run, the caller's or a procedure's.
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            return WORKER_PORT_ABORTED;
        }
    }

    if (PQpipelineSync(pg) == 0) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);  // as above
        return WORKER_PORT_ABORTED;
    }

    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    // Spin-free flush. Not fully sent: give the session up rather than
    // finish the send (k101); the reset also leaves pipeline mode.
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        PQexitPipelineMode(pg);
        return WORKER_PORT_ABORTED;
    }

    int32_t answered = 0;  // results seen so far
    int synced = 0;
    int64_t status = WORKER_PORT_OK;

    while (!synced) {
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested)) issue_cancel(conn);
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            status = WORKER_PORT_ABORTED;
            break;
        }

        if (PQisBusy(pg)) {
            int wait_ms = next_wait_ms(has_deadline, &deadline);
            if (wait_ms == 0) {
                // Drain to the Sync so the conn can leave pipeline mode
                // and take the ROLLBACK below (k101).
                cancel_and_drain(conn, pg, sock, 1);
                status = WORKER_PORT_ABORTED;
                break;
            }

            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                atomic_store(&conn->health, CONN_HEALTH_LOST);  // libpq busy
                status = WORKER_PORT_ABORTED;
                break;
            }
            if (rc == 0) {
                // Shutdown-poll wake-up — loop re-checks state.
                continue;
            }
            if (PQconsumeInput(pg) == 0) {
                atomic_store(&conn->health, CONN_HEALTH_LOST);  // libpq busy
                status = WORKER_PORT_ABORTED;
                break;
            }
            continue;
        }

        // Not busy → drain one result. In pipeline mode PQgetResult
        // returns a sequence ending in PGRES_PIPELINE_SYNC, with NULL
        // separators between queries. Stop at the Sync rather than count:
        // an error raised at the Sync itself (a deferred constraint with
        // no explicit COMMIT) is one result more.
        PGresult* r = PQgetResult(pg);
        if (r == NULL) continue;  // separator; loop re-checks PQisBusy
        const ExecStatusType rs = PQresultStatus(r);
        if (rs == PGRES_COPY_OUT || rs == PGRES_COPY_IN ||
            rs == PGRES_COPY_BOTH) {
            // COPY never reaches the Sync on its own: drop the session, as
            // cancel_and_drain does. The caller sees the connection lost.
            PQclear(r);
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            status = WORKER_PORT_ABORTED;
            break;
        }
        if (rs == PGRES_PIPELINE_SYNC) {
            synced = 1;
        } else if ((rs == PGRES_FATAL_ERROR || rs == PGRES_BAD_RESPONSE)
                   && conn->pipeline_error == NULL) {
            conn->pipeline_error = r;  // kept for pool_take_pipeline_error
            conn->pipeline_error_index =
                answered < query_count ? answered : query_count - 1;
            answered++;
            continue;
        }
        answered++;
        PQclear(r);
    }

    // Refused while anything is unread: a conn left in pipeline mode is of
    // no use to the next statement.
    if (PQexitPipelineMode(pg) == 0) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        status = WORKER_PORT_ABORTED;
    }

    // An error leaves the transaction aborted (INERROR). When the pipeline
    // opened it (the connection was idle before), roll it back here: its
    // own COMMIT was skipped. A transaction the caller already held stays
    // theirs, aborted: rolling it back would let their next statement run
    // in autocommit.
    if (before == PQTRANS_IDLE && PQtransactionStatus(pg) == PQTRANS_INERROR &&
        !must_stop(conn) && !bounded_rollback(conn, pg, sock)) {
        drop_session(conn);
    }

    return status;
}

// ─────────────────────────────────────────────────────────────────
// Single-query with params — ABI MINOR 1 path
// ─────────────────────────────────────────────────────────────────
//
// Mirrors `execute_single` but uses `PQsendQueryParams` so the SQL
// and the parameter values travel separately (Extended Query
// Protocol). The drain is the same too: `drain_into_chain`, keeping
// the head and the first error, before the worker posts.

static int64_t execute_single_params(native_conn_t* conn,
                                     const char* sql,
                                     int32_t n_params,
                                     const int32_t* param_types,
                                     const char* const* param_values,
                                     const int* param_lengths,
                                     const int* param_formats,
                                     int result_format,
                                     int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;

    // libpq accepts NULL for `paramTypes` when n_params == 0 (server
    // inference). For n_params > 0 we always provide the array (zeros
    // also mean inference), so we can pass it through directly.
    Oid* types_oid = NULL;
    if (n_params > 0 && param_types != NULL) {
        // Cast int32_t* → Oid* (Oid is unsigned int in libpq; same
        // width as int32_t on every supported platform).
        types_oid = (Oid*)param_types;
    }

    native_pool_free_result_chain(conn);

    if (PQsendQueryParams(pg,
                          sql,
                          n_params,
                          types_oid,
                          param_values,
                          param_lengths,
                          param_formats,
                          result_format) != 1) {
        // libpq builds this request message by message and keeps the ones it
        // had finished: they would go out ahead of the next statement. Give
        // the session up.
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        return WORKER_PORT_ABORTED;
    }

    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    // Spin-free flush (deadline computed above so it counts the send).
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);  // not fully sent (k101)
        return WORKER_PORT_ABORTED;
    }

    // Drain every result on the worker before posting, as execute_single
    // does since 2026-11-04. It used to post OK as soon as the first result
    // was complete (`!PQisBusy`) and leave the rest to the Dart side, which
    // waited for the ReadyForQuery in a blocking `PQgetResult` on the
    // isolate's thread, outside the deadline that `native_pool.h` promises
    // covers every result. And a COPY reached the Dart decoder as a result
    // and broke there, handing the slot back still in COPY; drain_into_chain
    // resets the slot and reports CONN_LOST instead.
    return drain_into_chain(conn, pg, sock, has_deadline, &deadline, 1);
}

// ─────────────────────────────────────────────────────────────────
// Multi-read execution path — ABI MINOR 2 (2026-07-28)
// ─────────────────────────────────────────────────────────────────
//
// Runs N read statements in ONE round-trip via the Simple Query
// Protocol (statements joined with `;`, one `PQsendQuery`) and
// PRESERVES every result set, unlike `execute_pipeline` which
// keeps only the first error. All results are drained into the per-conn chain
// (native_pool_chain_append) BEFORE the worker posts OK, so the Dart
// side never touches a blocking `PQgetResult` — it just dequeues the
// already-materialised chain via `poll_result`.
//
// Error semantics: a mid-statement error makes the server abort the
// implicit transaction; the error PGresult is appended to the chain
// (it carries the real server message) and the Dart side decides how
// to surface it. Timeout/shutdown/dispatch errors free the partial
// chain and return ABORTED.

static char* join_with_semicolons(char** queries, int32_t count) {
    size_t total = 1;  // trailing NUL
    for (int32_t i = 0; i < count; i++) {
        total += strlen(queries[i]);
        if (i > 0) total += 1;  // ';' separator
    }
    char* joined = (char*)malloc(total);
    if (joined == NULL) return NULL;
    char* p = joined;
    for (int32_t i = 0; i < count; i++) {
        if (i > 0) *p++ = ';';
        size_t len = strlen(queries[i]);
        memcpy(p, queries[i], len);
        p += len;
    }
    *p = '\0';
    return joined;
}

static int64_t execute_multi_read(native_conn_t* conn,
                                  char** queries,
                                  int32_t count,
                                  int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;

    // Defensive: drop any chain left over from an abandoned prior
    // multi-read (pool_release also does this, but a conn reused
    // without release must not accumulate stale results).
    native_pool_free_result_chain(conn);

    char* joined = join_with_semicolons(queries, count);
    if (joined == NULL) return WORKER_PORT_ABORTED;

    int rc_send = PQsendQuery(pg, joined);
    free(joined);
    if (rc_send != 1) return WORKER_PORT_ABORTED;

    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    // Spin-free flush; free the partial chain on abort, as drain_into_chain
    // does. Not fully sent: give the session up (k101).
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        native_pool_free_result_chain(conn);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        return WORKER_PORT_ABORTED;
    }

    return drain_into_chain(conn, pg, sock, has_deadline, &deadline, 0);
}

// ─────────────────────────────────────────────────────────────────
// Named prefixes — ABI MINOR 10
// ─────────────────────────────────────────────────────────────────
//
// A prefix whose text was registered with `pool_set_named_prefixes` goes as
// Bind/Execute of `_rp<token>_<gen>_<i>`, preceded by its Parse when the session
// does not have it yet. The Parse's result never reaches the chain, so the
// caller still sees one result per prefix. What each queued statement of a
// prefixed job is, in send order:
//   NP_PLAIN  an unnamed prefix, or the query       → chain
//   NP_PARSE  the Parse of a named prefix           → consumed here
//   NP_EXEC   the Execute of a named prefix         → chain
enum { NP_PLAIN = 0, NP_PARSE = 1, NP_EXEC = 2 };

static int32_t named_prefix_index(const native_conn_t* conn, const char* sql) {
    const struct native_pool* p = conn->pool;
    int32_t n = atomic_load(&p->n_named_prefixes);
    for (int32_t i = 0; i < n; i++) {
        if (strcmp(p->named_prefixes[i], sql) == 0) return i;
    }
    return -1;
}

// The session may have lost the statements (the caller ran DEALLOCATE ALL)
// or may still have some (a Parse failed after others succeeded): prepare
// everything again, under names that cannot collide with the old ones.
static void named_prefix_forget(native_conn_t* conn) {
    conn->named_ready = 0;
    conn->named_gen++;
}

// Queues prefix `sql`, named when registered, and records the kind and the
// registered index of each statement queued at `kind[*nt]`/`idx[*nt]`, with
// the caller's codes for the three kinds above (`codes[NP_*]`). Returns 1,
// or 0 when libpq refused one (what was queued before it keeps its record).
// `*queued` holds the indexes whose Parse this job already queued: a text
// that appears twice in one job is parsed once (a second Parse of the same
// name would fail with 42P05). If that Parse fails, every later Execute of
// the name fails in the same aborted pipeline. Defence in depth: the
// connector registers seven distinct texts and never repeats one in a job,
// so no test reaches this branch; it keeps the contract for other callers.
static int send_prefix(native_conn_t* conn, PGconn* pg, const char* sql,
                       const unsigned char codes[3], uint32_t* queued,
                       unsigned char* kind, int32_t* idx, int32_t* nt) {
    int32_t i = named_prefix_index(conn, sql);
    if (i < 0) {
        if (PQsendQueryParams(pg, sql, 0, NULL, NULL, NULL, NULL, 0) != 1) {
            return 0;
        }
        kind[*nt] = codes[NP_PLAIN];
        idx[(*nt)++] = -1;
        return 1;
    }
    char name[STMT_NAME_LEN];
    snprintf(name, sizeof(name), "_rp%016llx_%u_%d",
             (unsigned long long)conn->stmts.token, (unsigned)conn->named_gen,
             (int)i);
    if (!((conn->named_ready | *queued) & (1u << i))) {
        if (PQsendPrepare(pg, name, sql, 0, NULL) != 1) return 0;
        *queued |= (1u << i);
        kind[*nt] = codes[NP_PARSE];
        idx[(*nt)++] = i;
    }
    if (PQsendQueryPrepared(pg, name, 0, NULL, NULL, NULL, 0) != 1) return 0;
    kind[*nt] = codes[NP_EXEC];
    idx[(*nt)++] = i;
    return 1;
}

// Bookkeeping for one result of a named prefix; returns the result to pass
// on to the chain, or NULL when it was consumed. A Parse that succeeded
// marks its statement ready. A failed Parse makes the session forget and
// keeps its error in `*parse_err`, to stand in for its Execute's result
// (aborted, which explains nothing). A failed Execute makes it forget too:
// the usual cause is a caller that deallocated the statements (26000).
// Forgetting does not close the names of the old generation: after a 26000
// they are gone already; after a failed Parse, the ones that succeeded stay
// on the session until it ends (rare, and bounded by one per index for each
// such failure).
static PGresult* named_prefix_result(native_conn_t* conn, int kind,
                                     int32_t i, PGresult* r,
                                     PGresult** parse_err) {
    ExecStatusType st = PQresultStatus(r);
    if (kind == NP_PARSE) {
        if (st == PGRES_COMMAND_OK) {
            conn->named_ready |= (1u << i);
            PQclear(r);
        } else if (st == PGRES_FATAL_ERROR && *parse_err == NULL) {
            named_prefix_forget(conn);
            *parse_err = r;
        } else {
            PQclear(r);
        }
        return NULL;
    }
    if (kind == NP_EXEC) {
        if (*parse_err != NULL) {
            PQclear(r);
            r = *parse_err;
            *parse_err = NULL;
        } else if (st == PGRES_FATAL_ERROR) {
            named_prefix_forget(conn);
        }
    }
    return r;
}

// ─────────────────────────────────────────────────────────────────
// Prefixed Extended query — ABI MINOR 5 path (N prefixes: MINOR 6)
// ─────────────────────────────────────────────────────────────────
//
// The `n_prefix` prefixes (no params, one statement each) and `sql`
// (with params) go out in libpq pipeline mode under ONE Sync: one
// round-trip where a deferred BEGIN (MINOR 5) or a deferred session
// reset (MINOR 6) used to cost its own. Results are moved into the per-conn chain, as in
// `execute_multi_read`, because the worker must leave pipeline mode
// before posting and can only do so once every result up to
// PGRES_PIPELINE_SYNC has been consumed. The Sync marker itself is
// cleared here, so the caller sees each prefix's result in order, then
// the query's.
//
// On deadline expiry the worker cancels and keeps draining to the Sync
// for up to PREFIXED_CANCEL_GRACE_MS: a conn left in pipeline mode
// would refuse the caller's ROLLBACK. If the Sync never arrives the
// slot is flagged for reset. No ROLLBACK here, even
// when the connection was idle: the transaction the prefix opened belongs to the
// caller, as with the fused BEGIN of the simple path. The grace window is
// PREFIXED_CANCEL_GRACE_MS (defined above, shared by every path).

static int64_t execute_prefixed_params(native_conn_t* conn,
                                       char* const* prefixes,
                                       int32_t n_prefix,
                                       const char* sql,
                                       int32_t n_params,
                                       const int32_t* param_types,
                                       const char* const* param_values,
                                       const int* param_lengths,
                                       const int* param_formats,
                                       int result_format,
                                       int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;

    native_pool_free_result_chain(conn);

    Oid* types_oid = NULL;
    if (n_params > 0 && param_types != NULL) {
        types_oid = (Oid*)param_types;  // same width, see execute_single_params
    }

    // ABI MINOR 10: what each queued statement is (a named prefix may take
    // two: its Parse and its Execute), so the drain below can tell.
    size_t cap_tags = 2 * (size_t)n_prefix + 1;
    unsigned char* np_kind = (unsigned char*)malloc(cap_tags);
    int32_t* np_idx = (int32_t*)malloc(cap_tags * sizeof(int32_t));
    if (np_kind == NULL || np_idx == NULL) {
        free(np_kind);
        free(np_idx);
        return WORKER_PORT_ABORTED;
    }
#define PP_FREE() do { free(np_kind); free(np_idx); } while (0)

    if (PQenterPipelineMode(pg) == 0) {
        PP_FREE();
        return WORKER_PORT_ABORTED;
    }

    int32_t nt = 0;
    uint32_t queued = 0;
    int64_t status = WORKER_PORT_OK;
    for (int32_t i = 0; i < n_prefix && status == WORKER_PORT_OK; i++) {
        static const unsigned char codes[3] = {NP_PLAIN, NP_PARSE, NP_EXEC};
        if (!send_prefix(conn, pg, prefixes[i], codes, &queued, np_kind,
                         np_idx, &nt)) {
            status = WORKER_PORT_ABORTED;
        }
    }
    if (status == WORKER_PORT_OK) {
        if (PQsendQueryParams(pg, sql, n_params, types_oid, param_values,
                              param_lengths, param_formats, result_format)
                != 1) {
            status = WORKER_PORT_ABORTED;
        } else {
            np_kind[nt] = NP_PLAIN;
            np_idx[nt++] = -1;
        }
    }
    // A queued statement cannot be taken back, and a Sync would run it although
    // the call fails: give the session up, which drops it (k163).
    if (status != WORKER_PORT_OK) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        PP_FREE();
        return WORKER_PORT_ABORTED;
    }
    if (PQpipelineSync(pg) == 0) {
        PQexitPipelineMode(pg);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        PP_FREE();
        return WORKER_PORT_ABORTED;
    }

    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    // Not fully sent: give the session up rather than finish the send,
    // which would run the statements after the caller was told they timed
    // out (a cancel is ignored while the server is still reading). k101.
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        PQexitPipelineMode(pg);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        native_pool_free_result_chain(conn);
        PP_FREE();
        return WORKER_PORT_ABORTED;
    }

    int cancelled = 0;
    int synced = 0;
    int copy_hit = 0;
    int32_t ki = 0;
    PGresult* parse_err = NULL;  // a named prefix's failed Parse (MINOR 10)
    while (!synced) {
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested) && !cancelled) {
                issue_cancel(conn);
            }
            status = WORKER_PORT_ABORTED;
            break;
        }

        if (PQisBusy(pg)) {
            int wait_ms = next_wait_ms(has_deadline, &deadline);
            if (wait_ms == 0) {
                if (cancelled) break;  // grace expired without the Sync
                issue_cancel(conn);
                cancelled = 1;
                status = WORKER_PORT_ABORTED;
                has_deadline = 1;
                compute_deadline(&deadline, PREFIXED_CANCEL_GRACE_MS);
                continue;
            }

            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                status = WORKER_PORT_ABORTED;
                break;
            }
            if (rc == 0) continue;  // shutdown-poll tick or deadline
            if (PQconsumeInput(pg) == 0) {
                status = WORKER_PORT_ABORTED;
                break;
            }
            continue;
        }

        // Not busy → one result. NULL separates the queued statements.
        PGresult* r = PQgetResult(pg);
        if (r == NULL) continue;
        ExecStatusType st = PQresultStatus(r);
        if (st == PGRES_COPY_OUT || st == PGRES_COPY_IN ||
            st == PGRES_COPY_BOTH) {
            // COPY is not supported here. In a COPY state libpq hands back
            // a fresh PGRES_COPY_* result on every PQgetResult, never NULL
            // nor the Sync, with PQisBusy false: this loop would spin past
            // the deadline, appending a result to the chain on every pass.
            // Reconnect below, as cached_pipeline does.
            PQclear(r);
            copy_hit = 1;
            break;
        }
        if (st == PGRES_PIPELINE_SYNC) {
            PQclear(r);
            synced = 1;
            continue;
        }
        if (ki < nt) {
            // Bookkeeping first, also on a cancelled job: a Parse that ran
            // left its statement on the session.
            int kind = np_kind[ki];
            int32_t idx = np_idx[ki];
            ki++;
            if (kind != NP_PLAIN) {
                r = named_prefix_result(conn, kind, idx, r, &parse_err);
                if (r == NULL) continue;
            }
        }
        if (status != WORKER_PORT_OK || !native_pool_chain_append(conn, r)) {
            PQclear(r);
            status = WORKER_PORT_ABORTED;
        }
    }
    if (parse_err != NULL) PQclear(parse_err);
    PP_FREE();
#undef PP_FREE

    if (copy_hit) {
        // Reconnect now rather than flag the slot for later, for the reason
        // given in drain_into_chain: a deferred reset could leave the
        // backend in COPY, holding its locks and transaction. No
        // PQexitPipelineMode: it fails in COPY, and the reset drops the
        // session anyway.
        native_pool_free_result_chain(conn);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        native_pool_worker_reset(conn);
        return WORKER_PORT_CONN_LOST;
    }

    if (!synced || PQexitPipelineMode(pg) == 0) {
        // Still in pipeline mode: unusable for the next simple query.
        // Flag the slot so the next acquire resets the link first.
        PQexitPipelineMode(pg);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        status = WORKER_PORT_ABORTED;
    }
    if (status != WORKER_PORT_OK) native_pool_free_result_chain(conn);
    return status;
}

// ─────────────────────────────────────────────────────────────────
// Cached Extended query — ABI MINOR 7 path
// ─────────────────────────────────────────────────────────────────
//
// The query runs as a named prepared statement kept in the
// connection's LRU (`conn->stmts`, stmt_cache.h), always in libpq
// pipeline mode, so a timeout cancels and drains to the Sync on a hit as
// on a miss (the wire carries the same Bind/Execute/Sync as a bare
// `PQsendQueryPrepared`):
//
//   [segment 1, only when names await close]  Close ... Sync
//                                     (fallback: DEALLOCATE Sync, per name)
//   [segment 2]  prefixes ... [Prepare on a miss] QueryPrepared  Sync
//
// An error inside a segment aborts the rest of THAT segment only, so a
// failed DEALLOCATE (the statement was already gone) never touches the
// query. Without `Close`, names evicted while the connection sits in a
// transaction are deallocated first, under a savepoint
// (`flush_closes_in_transaction`). The caller sees the same chain as `execute_prefixed_params`:
// one result per prefix, then the query's (or the Prepare's error when
// the Prepare failed). Timeout handling is that path's too.

// K_NPARSE: the Parse of a named prefix (ABI MINOR 10); its Execute is a
// K_CHAIN whose `kitem` is the registered index (-1 for an unnamed prefix).
enum { K_DISCARD = 0, K_CHAIN = 1, K_PREPARE = 2, K_QUERY = 3, K_NPARSE = 4 };

// `PQsendClosePrepared` exists from libpq 17, and the libpq this library runs
// with may be older than the one it was built against (a pre-built binary).
// The weak reference is then null, where a strong one would kill the process
// at the first call, so the choice between Close and the DEALLOCATE fallback
// is made at run time. Defining SLINGSHOT_NO_CLOSE_PREPARED at build time
// forces the fallback on a newer libpq, so tests can cover it on any build
// host.
#if defined(LIBPQ_HAS_CLOSE_PREPARED) && !defined(SLINGSHOT_NO_CLOSE_PREPARED)
extern int PQsendClosePrepared(PGconn* conn, const char* stmtName)
    __attribute__((weak));
#define STMT_HAS_CLOSE 1
#define STMT_USE_CLOSE (PQsendClosePrepared != NULL)
#else
#define STMT_HAS_CLOSE 0
#define STMT_USE_CLOSE 0
#endif

// 26000: invalid_sql_statement_name (the statement is gone).
static int is_missing_statement(const char* state) {
    return state != NULL && strcmp(state, "26000") == 0;
}

// 0A000 is the generic feature_not_supported; only the one raised by the
// plan cache's revalidation ("cached plan must not change result type",
// after a schema change) means the statement went stale. The source
// function is matched instead of the message, which is localised.
static int is_stale_plan(PGresult* r, const char* state) {
    if (state == NULL || strcmp(state, "0A000") != 0) return 0;
    const char* fn = PQresultErrorField(r, PG_DIAG_SOURCE_FUNCTION);
    return fn != NULL && strcmp(fn, "RevalidateCachedQuery") == 0;
}

// Whether names queued for close can go out in segment 1 now. A Close of
// a missing name is not an error in the protocol, so with libpq >= 17 the
// only state to avoid is an aborted transaction (the server would reject
// it). `DEALLOCATE` of a missing name IS an error, so the fallback sends
// it in segment 1 only on an idle connection, each in its own implicit
// transaction (its own Sync); inside the caller's transaction it goes
// through `flush_closes_in_transaction` instead.
static int pending_close_allowed(PGconn* pg) {
    PGTransactionStatusType ts = PQtransactionStatus(pg);
    return ts == PQTRANS_IDLE || (STMT_USE_CLOSE && ts == PQTRANS_INTRANS);
}

// Runs `sql` (Simple protocol, may hold several statements) and discards
// its results, with the worker's discipline: non-blocking, under a
// deadline of its own of `timeout_ms` (0 = none; each round-trip of a
// cached job gets the full timeout, as the retry does) and the shutdown
// poll. On expiry it cancels and keeps draining for up to
// PREFIXED_CANCEL_GRACE_MS; if the results never end, the slot is flagged
// for reset. Returns 1 when every result was drained without a cancel,
// 0 otherwise (cancelled, shutdown, lost link).
static int exec_bounded(native_conn_t* conn, const char* sql,
                        int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0 || PQsendQuery(pg, sql) != 1) return 0;

    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);
    int cancelled = 0;
    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        // Not fully sent: give the session up (see execute_prefixed_params).
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        return 0;
    }
    while (1) {
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested) && !cancelled) {
                issue_cancel(conn);
            }
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            return 0;
        }
        if (PQisBusy(pg)) {
            int wait_ms = next_wait_ms(has_deadline, &deadline);
            if (wait_ms == 0) {
                if (cancelled) {  // grace expired: results never ended
                    atomic_store(&conn->health, CONN_HEALTH_LOST);
                    return 0;
                }
                issue_cancel(conn);
                cancelled = 1;
                has_deadline = 1;
                compute_deadline(&deadline, PREFIXED_CANCEL_GRACE_MS);
                continue;
            }
            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                return 0;
            }
            if (rc == 0) continue;
            if (PQconsumeInput(pg) == 0) {
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                return 0;
            }
            continue;
        }
        PGresult* r = PQgetResult(pg);
        if (r == NULL) return !cancelled;
        PQclear(r);
    }
}

// Fallback only: deallocates the queued names inside the caller's open
// transaction without risking it. The names in the queue were all
// confirmed prepared (a statement found missing is never queued), so a
// failure means someone deallocated it by hand; the savepoint turns that
// into a no-op instead of an aborted transaction. A round-trip of its
// own, bounded by the job's timeout: it runs only when statements were
// evicted inside a transaction, which a cache sized to the working set
// makes rare. On failure the names after the culprit stay on the server
// until the session ends. Returns 0 when the round-trip itself failed
// (timeout, lost link); the job then aborts.
static int flush_closes_in_transaction(native_conn_t* conn,
                                       int64_t timeout_ms) {
    stmt_cache_t* c = &conn->stmts;
    PGconn* pg = conn->pg;
    size_t cap = 64 + (size_t)c->n_pending * (STMT_NAME_LEN + 16);
    char* sql = (char*)malloc(cap);
    if (sql == NULL) return 1;  // retried on a later job
    size_t len = (size_t)snprintf(sql, cap, "SAVEPOINT _ss_close;");
    for (int32_t i = 0; i < c->n_pending; i++) {
        len += (size_t)snprintf(sql + len, cap - len, "DEALLOCATE \"%s\";",
                                c->pending[i]);
    }
    snprintf(sql + len, cap - len, "RELEASE SAVEPOINT _ss_close");
    stmt_cache_pending_clear(c);
    int ok = exec_bounded(conn, sql, timeout_ms);
    free(sql);
    if (!ok) return 0;
    if (PQtransactionStatus(pg) == PQTRANS_INERROR) {
        return exec_bounded(conn,
                            "ROLLBACK TO SAVEPOINT _ss_close; "
                            "RELEASE SAVEPOINT _ss_close",
                            timeout_ms);
    }
    return 1;
}

static int send_close(PGconn* pg, const char* name) {
#if STMT_HAS_CLOSE
    if (STMT_USE_CLOSE) return PQsendClosePrepared(pg, name);
#endif
    char sql[STMT_NAME_LEN + 16];
    snprintf(sql, sizeof(sql), "DEALLOCATE \"%s\"", name);
    return PQsendQueryParams(pg, sql, 0, NULL, NULL, NULL, NULL, 0);
}

// Drops the last node of the result chain (the query's result before a
// retry; a batch retry calls it once per statement). Each call walks the
// chain from the head, so a batch retry is O(N²) in the batch size: fine
// for the handful of reads a batch carries, and it only runs on a retry.
static void chain_drop_tail(native_conn_t* conn) {
    pg_result_node_t* node = conn->chain_head;
    if (node == NULL) return;
    if (node->next == NULL) {
        native_pool_free_result_chain(conn);
        return;
    }
    while (node->next != conn->chain_tail) node = node->next;
    PQclear(conn->chain_tail->result);
    free(conn->chain_tail);
    node->next = NULL;
    conn->chain_tail = node;
}

// One statement of a cached job (ABI MINOR 7: one; MINOR 8: a batch).
typedef struct {
    const char* sql;
    int32_t n_params;
    const int32_t* types;          // into the slot's flat arrays
    const char* const* values;
    const int* lengths;
    const int* formats;
    int32_t dup_of;                // earlier item with the same key, or -1
    stmt_entry_t* entry;           // cache hit (of this item or of dup_of)
    char fresh[STMT_NAME_LEN];     // name of a Prepare this job sends
    const char* name;              // NULL = unnamed
    int do_prepare;
    int prepared_ok;               // the server confirmed the Prepare
    PGresult* prep_err;            // the Prepare's error, takes the query's place
} batch_item_t;

// One cached job, laid out as above, for `n_items` statements: each sends
// its Prepare (on a miss) and its query in segment 2, after the prefixes.
// `items[i].prepared_ok` is set when the server confirmed item i's Prepare
// (the caller then caches its name). An item with `name` NULL goes unnamed.
// Results reach the chain as one per prefix, then one per item, in order.
static int64_t cached_pipeline(native_conn_t* conn,
                               char* const* prefixes,
                               int32_t n_prefix,
                               int flush_pending,
                               batch_item_t* items,
                               int32_t n_items,
                               int result_format,
                               int64_t timeout_ms) {
    PGconn* pg = conn->pg;
    int sock = PQsocket(pg);
    if (sock < 0) return WORKER_PORT_ABORTED;
    stmt_cache_t* c = &conn->stmts;

    int32_t n_close = flush_pending ? c->n_pending : 0;
    size_t cap_kinds = (size_t)n_close + 2 * (size_t)n_prefix
        + 2 * (size_t)n_items;
    unsigned char* kinds = (unsigned char*)malloc(cap_kinds);
    int32_t* kitem = (int32_t*)malloc(cap_kinds * sizeof(int32_t));
    if (kinds == NULL || kitem == NULL) {
        free(kinds);
        free(kitem);
        return WORKER_PORT_ABORTED;
    }
#define CP_FREE() do { free(kinds); free(kitem); } while (0)

    if (PQenterPipelineMode(pg) == 0) {
        CP_FREE();
        return WORKER_PORT_ABORTED;
    }

    int32_t nk = 0;
    int expected_syncs = 0;
    int64_t status = WORKER_PORT_OK;

    // Segment 1 — close evicted names. With Close, one Sync for all; with
    // the DEALLOCATE fallback (idle connection only), one Sync per name,
    // so one already gone does not abort the others.
    for (int32_t i = 0; i < n_close && status == WORKER_PORT_OK; i++) {
        if (send_close(pg, c->pending[i]) != 1) {
            status = WORKER_PORT_ABORTED;
            break;
        }
        kitem[nk] = -1;
        kinds[nk++] = K_DISCARD;
        if (!STMT_USE_CLOSE || i == n_close - 1) {
            if (PQpipelineSync(pg) == 0) {
                PQexitPipelineMode(pg);
                atomic_store(&conn->health, CONN_HEALTH_LOST);
                CP_FREE();
                return WORKER_PORT_ABORTED;
            }
            expected_syncs++;
        }
    }
    // Once on the wire (or failed to go), the names are done with: a name
    // whose close did not run stays on the server until the session ends.
    if (n_close > 0) stmt_cache_pending_clear(c);

    // Segment 2 — prefixes, then per item: Prepare on a miss, the query.
    int32_t seg2_start = nk;
    uint32_t nqueued = 0;
    for (int32_t i = 0; i < n_prefix && status == WORKER_PORT_OK; i++) {
        static const unsigned char codes[3] = {K_CHAIN, K_NPARSE, K_CHAIN};
        if (!send_prefix(conn, pg, prefixes[i], codes, &nqueued, kinds, kitem,
                         &nk)) {
            status = WORKER_PORT_ABORTED;
        }
    }
    for (int32_t i = 0; i < n_items && status == WORKER_PORT_OK; i++) {
        batch_item_t* it = &items[i];
        const Oid* types_oid = (it->n_params > 0 && it->types != NULL)
            ? (const Oid*)it->types : NULL;  // same width, see execute_single_params
        if (it->do_prepare && it->name != NULL) {
            if (PQsendPrepare(pg, it->name, it->sql, it->n_params, types_oid)
                    != 1) {
                status = WORKER_PORT_ABORTED;
                break;
            }
            kitem[nk] = i;
            kinds[nk++] = K_PREPARE;
        }
        int sent = (it->name != NULL)
            ? PQsendQueryPrepared(pg, it->name, it->n_params, it->values,
                                  it->lengths, it->formats, result_format)
            : PQsendQueryParams(pg, it->sql, it->n_params, types_oid,
                                it->values, it->lengths, it->formats,
                                result_format);
        if (sent != 1) {
            status = WORKER_PORT_ABORTED;
            break;
        }
        kitem[nk] = i;
        kinds[nk++] = K_QUERY;
    }
    // A failed send, a Close included, gives the session up as in
    // execute_prefixed_params: no Sync goes after what is already queued. The
    // chain may hold the prefixes' results (a retry).
    if (status != WORKER_PORT_OK) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        CP_FREE();
        native_pool_free_result_chain(conn);
        return WORKER_PORT_ABORTED;
    }
    if (nk > seg2_start) {
        if (PQpipelineSync(pg) == 0) {
            PQexitPipelineMode(pg);
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            CP_FREE();
            return WORKER_PORT_ABORTED;
        }
        expected_syncs++;
    }
    int has_deadline = (timeout_ms > 0);
    struct timespec deadline;
    if (has_deadline) compute_deadline(&deadline, timeout_ms);

    if (flush_outgoing(conn, pg, sock, has_deadline, &deadline)
            != WORKER_PORT_OK) {
        // Not fully sent: give the session up (see execute_prefixed_params).
        PQexitPipelineMode(pg);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        CP_FREE();
        native_pool_free_result_chain(conn);
        return WORKER_PORT_ABORTED;
    }

    int cancelled = 0;
    int copy_hit = 0;
    int syncs = 0;
    int32_t ki = 0;
    PGresult* nparse_err = NULL;  // a named prefix's failed Parse (MINOR 10)
    while (syncs < expected_syncs) {
        if (must_stop(conn)) {
            if (atomic_load(&conn->shutdown_requested) && !cancelled) {
                issue_cancel(conn);
            }
            status = WORKER_PORT_ABORTED;
            break;
        }

        if (PQisBusy(pg)) {
            int wait_ms = next_wait_ms(has_deadline, &deadline);
            if (wait_ms == 0) {
                if (cancelled) break;  // grace expired without the Sync
                issue_cancel(conn);
                cancelled = 1;
                status = WORKER_PORT_ABORTED;
                has_deadline = 1;
                compute_deadline(&deadline, PREFIXED_CANCEL_GRACE_MS);
                continue;
            }

            int rc = wait_socket(sock, POLLIN, wait_ms, NULL);
            if (rc < 0) {
                if (errno == EINTR) continue;
                status = WORKER_PORT_ABORTED;
                break;
            }
            if (rc == 0) continue;
            if (PQconsumeInput(pg) == 0) {
                status = WORKER_PORT_ABORTED;
                break;
            }
            continue;
        }

        PGresult* r = PQgetResult(pg);
        if (r == NULL) continue;  // separator between queued statements
        ExecStatusType st = PQresultStatus(r);
        if (st == PGRES_COPY_OUT || st == PGRES_COPY_IN ||
            st == PGRES_COPY_BOTH) {
            // COPY is not supported here. In a COPY state libpq hands back
            // a fresh PGRES_COPY_* result on every PQgetResult, never NULL
            // nor the Sync, with PQisBusy false: this loop would spin past
            // the deadline holding the slot. Reconnect below, as
            // drain_into_chain does.
            PQclear(r);
            copy_hit = 1;
            break;
        }
        if (st == PGRES_PIPELINE_SYNC) {
            PQclear(r);
            syncs++;
            continue;
        }
        if (ki >= nk) {  // defensive: more results than statements
            PQclear(r);
            continue;
        }
        int kind = kinds[ki];
        int32_t idx = kitem[ki];
        ki++;
        if (kind == K_NPARSE || (kind == K_CHAIN && idx >= 0)) {
            r = named_prefix_result(conn,
                                    kind == K_NPARSE ? NP_PARSE : NP_EXEC,
                                    idx, r, &nparse_err);
            if (r == NULL) continue;
            st = PQresultStatus(r);
        }
        if (kind == K_PREPARE) {
            // Recorded even on a cancelled job: the statement exists.
            batch_item_t* it = &items[idx];
            if (st == PGRES_COMMAND_OK) {
                it->prepared_ok = 1;
                PQclear(r);
            } else if (st == PGRES_FATAL_ERROR && it->prep_err == NULL) {
                it->prep_err = r;  // takes the query's place below
            } else {
                PQclear(r);
            }
            continue;
        }
        if (kind == K_DISCARD || status != WORKER_PORT_OK) {
            PQclear(r);
            continue;
        }
        if (kind == K_QUERY && items[idx].prep_err != NULL) {
            // The query was aborted by the failed Prepare; the Prepare's
            // error is the one that explains it (syntax, unknown table).
            PQclear(r);
            r = items[idx].prep_err;
            items[idx].prep_err = NULL;
        }
        if (!native_pool_chain_append(conn, r)) {
            PQclear(r);
            status = WORKER_PORT_ABORTED;
        }
    }
    for (int32_t i = 0; i < n_items; i++) {
        if (items[i].prep_err != NULL) {
            PQclear(items[i].prep_err);
            items[i].prep_err = NULL;
        }
    }
    if (nparse_err != NULL) PQclear(nparse_err);
    CP_FREE();
#undef CP_FREE

    if (copy_hit) {
        // Reconnect now rather than flag the slot for later, for the reason
        // given in drain_into_chain: a deferred reset could leave the
        // backend in COPY, holding its locks and transaction. The new
        // session has none of this batch's statements, so nothing prepared
        // here may reach the cache (execute_batch inserts on prepared_ok).
        for (int32_t i = 0; i < n_items; i++) items[i].prepared_ok = 0;
        native_pool_free_result_chain(conn);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        native_pool_worker_reset(conn);
        return WORKER_PORT_CONN_LOST;
    }

    if (syncs < expected_syncs || PQexitPipelineMode(pg) == 0) {
        // Still in pipeline mode: flag the slot for reset, as
        // execute_prefixed_params does.
        PQexitPipelineMode(pg);
        atomic_store(&conn->health, CONN_HEALTH_LOST);
        status = WORKER_PORT_ABORTED;
    }
    if (status != WORKER_PORT_OK) native_pool_free_result_chain(conn);
    return status;
}

static int same_key(const batch_item_t* a, const batch_item_t* b) {
    if (a->n_params != b->n_params || strcmp(a->sql, b->sql) != 0) return 0;
    for (int32_t i = 0; i < a->n_params; i++) {
        int32_t x = (a->types != NULL) ? a->types[i] : 0;
        int32_t y = (b->types != NULL) ? b->types[i] : 0;
        if (x != y) return 0;
    }
    return 1;
}

// ABI MINOR 8: `n_items` Extended statements in one pipeline, through the
// statement cache when `use_cache` and the cache is on (unnamed otherwise).
// The statements' params are consecutive in the flat arrays. Retries the
// whole batch once on a stale statement or a taken name when the
// connection is idle after the error (see `pool_submit_batch`).
static int64_t execute_batch(native_conn_t* conn,
                             char* const* prefixes,
                             int32_t n_prefix,
                             int32_t n_items,
                             char* const* sqls,
                             const int32_t* counts,
                             const int32_t* param_types,
                             const char* const* param_values,
                             const int* param_lengths,
                             const int* param_formats,
                             int result_format,
                             int use_cache,
                             int64_t timeout_ms) {
    stmt_cache_t* c = &conn->stmts;
    int32_t cap = atomic_load(&conn->pool->stmt_capacity);
    if (cap != c->capacity) stmt_cache_set_capacity(c, cap);
    int caching = use_cache && c->capacity > 0;

    batch_item_t* items =
        (batch_item_t*)calloc((size_t)n_items, sizeof(batch_item_t));
    if (items == NULL) return WORKER_PORT_ABORTED;
    int32_t off = 0;
    for (int32_t i = 0; i < n_items; i++) {
        batch_item_t* it = &items[i];
        it->sql = sqls[i];
        it->n_params = counts[i];
        it->types = (counts[i] > 0 && param_types != NULL)
            ? param_types + off : NULL;
        it->values = (counts[i] > 0) ? param_values + off : NULL;
        it->lengths = (counts[i] > 0) ? param_lengths + off : NULL;
        it->formats = (counts[i] > 0) ? param_formats + off : NULL;
        off += counts[i];
    }

    native_pool_free_result_chain(conn);

    for (int attempt = 0; ; attempt++) {
        // A retry runs without the prefixes: they already ran, and their
        // results are already in the chain.
        char* const* pfx = (attempt == 0) ? prefixes : NULL;
        int32_t npfx = (attempt == 0) ? n_prefix : 0;

        if (!STMT_USE_CLOSE && c->n_pending > 0 &&
            PQtransactionStatus(conn->pg) == PQTRANS_INTRANS) {
            if (!flush_closes_in_transaction(conn, timeout_ms)) {
                native_pool_free_result_chain(conn);
                free(items);
                return WORKER_PORT_ABORTED;
            }
        }
        // Names. A key repeated inside the batch reuses the earlier
        // item's name: one Prepare, or one cache entry, per key.
        for (int32_t i = 0; i < n_items; i++) {
            batch_item_t* it = &items[i];
            it->dup_of = -1;
            it->entry = NULL;
            it->name = NULL;
            it->do_prepare = 0;
            it->prepared_ok = 0;
            it->prep_err = NULL;
            if (!caching) continue;
            for (int32_t j = 0; j < i; j++) {
                if (items[j].dup_of < 0 && same_key(&items[j], it)) {
                    it->dup_of = j;
                    break;
                }
            }
            if (it->dup_of >= 0) {
                it->entry = items[it->dup_of].entry;
                it->name = items[it->dup_of].name;
                continue;
            }
            it->entry = stmt_cache_lookup(c, it->sql, it->n_params, it->types);
            if (it->entry != NULL) {
                it->name = it->entry->name;
            } else {
                stmt_cache_next_name(c, it->fresh);
                it->name = it->fresh;
                it->do_prepare = 1;
            }
        }
        int flush = c->n_pending > 0 && pending_close_allowed(conn->pg);
        // A cancel left behind since the last wait: nothing more goes to
        // this session, a retry included.
        if (atomic_load(&conn->session_dropped)) {
            native_pool_free_result_chain(conn);
            free(items);
            return WORKER_PORT_ABORTED;
        }

        int64_t status = cached_pipeline(conn, pfx, npfx, flush, items,
                                         n_items, result_format, timeout_ms);

        // Retry decision first, while the hit entries are still valid (the
        // inserts below can evict them). The query results are the last
        // n_items of the chain; the first error among them decides.
        int retry = 0;
        if (status == WORKER_PORT_OK && caching) {
            int32_t len = 0;
            for (pg_result_node_t* n = conn->chain_head; n; n = n->next) len++;
            pg_result_node_t* node = conn->chain_head;
            for (int32_t k = 0; node != NULL && k < len - n_items; k++) {
                node = node->next;
            }
            for (int32_t i = 0; node != NULL && i < n_items;
                 i++, node = node->next) {
                PGresult* q = node->result;
                if (!is_error_status(PQresultStatus(q))) continue;
                const char* state = PQresultErrorField(q, PG_DIAG_SQLSTATE);
                batch_item_t* it = &items[i];
                batch_item_t* owner = (it->dup_of >= 0) ? &items[it->dup_of]
                                                        : it;
                if (owner->entry != NULL && is_missing_statement(state)) {
                    stmt_cache_remove(c, owner->entry, 0);  // gone
                    owner->entry = NULL;
                    retry = 1;
                } else if (owner->entry != NULL && is_stale_plan(q, state)) {
                    stmt_cache_remove(c, owner->entry, 1);  // close it
                    owner->entry = NULL;
                    retry = 1;
                } else if (owner->do_prepare && state != NULL &&
                           strcmp(state, "42P05") == 0) {
                    retry = 1;  // name taken by the caller's own PREPARE
                }
                break;  // later results were aborted by this one
            }
            if (retry) {
                // A stale statement usually means the session lost them
                // all (DEALLOCATE ALL, a reset): drop every other entry
                // this batch hit too, so the retry prepares afresh instead
                // of failing on the next stale one. Close them, in case they
                // do still exist (a Close of a missing name is harmless; the
                // DEALLOCATE fallback isolates each in its own Sync).
                for (int32_t i = 0; i < n_items; i++) {
                    batch_item_t* it = &items[i];
                    if (it->dup_of < 0 && it->entry != NULL &&
                        stmt_cache_contains(c, it->entry)) {
                        stmt_cache_remove(c, it->entry, 1);
                    }
                }
            }
        }
        for (int32_t i = 0; i < n_items; i++) {
            if (items[i].prepared_ok) {
                stmt_cache_insert(c, items[i].sql, items[i].n_params,
                                  items[i].types, items[i].fresh);
            }
        }
        // Inside a transaction the error already aborted it: hand it back.
        if (status != WORKER_PORT_OK || !retry || attempt > 0 ||
            PQtransactionStatus(conn->pg) != PQTRANS_IDLE) {
            free(items);
            return status;
        }
        for (int32_t i = 0; i < n_items; i++) chain_drop_tail(conn);
    }
}

static int64_t execute_cached(native_conn_t* conn,
                              char* const* prefixes,
                              int32_t n_prefix,
                              const char* sql,
                              int32_t n_params,
                              const int32_t* param_types,
                              const char* const* param_values,
                              const int* param_lengths,
                              const int* param_formats,
                              int result_format,
                              int64_t timeout_ms) {
    stmt_cache_t* c = &conn->stmts;
    int32_t cap = atomic_load(&conn->pool->stmt_capacity);
    if (cap != c->capacity) stmt_cache_set_capacity(c, cap);

    if (c->capacity == 0 && c->n_pending == 0) {
        // Cache off and nothing left to close: exactly the uncached paths.
        if (n_prefix > 0) {
            return execute_prefixed_params(conn, prefixes, n_prefix, sql,
                                           n_params, param_types,
                                           param_values, param_lengths,
                                           param_formats, result_format,
                                           timeout_ms);
        }
        return execute_single_params(conn, sql, n_params, param_types,
                                     param_values, param_lengths,
                                     param_formats, result_format,
                                     timeout_ms);
    }
    // The one-statement case of a cached batch (ABI MINOR 8 generalised the
    // MINOR 7 path; `pool_submit_query_cached` keeps its contract).
    char* const sqls[1] = {(char*)sql};
    const int32_t counts[1] = {n_params};
    return execute_batch(conn, prefixes, n_prefix, 1, sqls, counts,
                         param_types, param_values, param_lengths,
                         param_formats, result_format, 1, timeout_ms);
}

// ─────────────────────────────────────────────────────────────────
// Link loss: detection and sliced reconnect (ABI MINOR 3)
// ─────────────────────────────────────────────────────────────────
//
// Why NOT `PQreset`. The blocking variant has no check-point: it would
// not see `shutdown_requested` until it returned, and `pool_destroy`
// joins this worker with no deadline of its own (see `native_pool.h`).
// `PQresetStart`/`PQresetPoll` expose exactly the sliced shape
// `flush_outgoing` already implements, so the waits of the reset obey
// `shutdown_requested` on the same ~1s granularity.
//
// Only the worker may call this: it touches `conn->pg`, and this worker
// is the single thread libpq §32.21 allows to do so.

// Why not always `PQresetStart`. Its asynchronous form ignores
// `connect_timeout`: the caller keeps the time, and has no way to tell libpq
// "enough of this host, try the next". A first host that never answers would
// use up the whole budget, and the next reset would start from it again, so
// the hosts after it were never reached. With several hosts the worker
// therefore gives each one a share of the budget and, when a share runs out,
// opens a new connection over the hosts after it. Whether a failure moves on
// (a refusal, the wrong `target_session_attrs`) or ends the attempt (an error
// the server reports, such as a bad password) stays libpq's decision, as in
// the first connection.

#define WORKER_RESET_BUDGET_MS ((int64_t)5000)

static const char* option_value(const PQconninfoOption* opts,
                                const char* keyword) {
    for (const PQconninfoOption* o = opts; o->keyword != NULL; o++) {
        if (strcmp(o->keyword, keyword) == 0) return o->val;
    }
    return NULL;
}

static int option_is(const PQconninfoOption* opts, const char* keyword,
                     const char* value) {
    const char* v = option_value(opts, keyword);
    return v != NULL && strcmp(v, value) == 0;
}

static int list_length(const char* list) {
    int n = 1;
    for (; *list != '\0'; list++) n += *list == ',';
    return n;
}

// A comma-separated libpq list from item `index` on. A list of one item
// serves every host, as libpq does with `port`.
static const char* list_from(const char* list, int index) {
    if (list_length(list) == 1) return list;
    while (index > 0) index -= *list++ == ',';
    return list;
}

static int list_item_is(const char* list, int index, const char* value) {
    if (list == NULL || value == NULL) return 0;
    const char* item = list_from(list, index);
    size_t len = strcspn(item, ",");
    return strlen(value) == len && memcmp(item, value, len) == 0;
}

// libpq counts hosts by `hostaddr` when it is given, by `host` otherwise.
static int host_count(const PQconninfoOption* opts) {
    const char* hosts = option_value(opts, "hostaddr");
    if (hosts == NULL || *hosts == '\0') hosts = option_value(opts, "host");
    return hosts == NULL ? 1 : list_length(hosts);
}

PQconninfoOption* native_pool_worker_walk_options(PGconn* pg) {
    PQconninfoOption* opts = PQconninfo(pg);
    if (opts == NULL) return NULL;
    // `prefer-standby` goes over the list twice, and `random` follows an
    // order drawn inside the PGconn: both stay with libpq's own reset.
    if (host_count(opts) > 1 &&
        !option_is(opts, "target_session_attrs", "prefer-standby") &&
        !option_is(opts, "load_balance_hosts", "random")) {
        return opts;
    }
    PQconninfoFree(opts);
    return NULL;
}

// Starts a connection over the hosts from `first` on, every other option as
// in the first connection. NULL when out of memory.
static PGconn* start_from_host(const PQconninfoOption* opts, int first) {
    size_t n = 0;
    while (opts[n].keyword != NULL) n++;
    const char** keywords = calloc(n + 1, sizeof(*keywords));
    const char** values = calloc(n + 1, sizeof(*values));
    PGconn* pg = NULL;
    if (keywords != NULL && values != NULL) {
        n = 0;
        for (const PQconninfoOption* o = opts; o->keyword != NULL; o++) {
            // The service file was already read into the other options.
            if (o->val == NULL || strcmp(o->keyword, "service") == 0) continue;
            int per_host = strcmp(o->keyword, "host") == 0 ||
                           strcmp(o->keyword, "hostaddr") == 0 ||
                           strcmp(o->keyword, "port") == 0;
            keywords[n] = o->keyword;
            values[n++] = per_host ? list_from(o->val, first) : o->val;
        }
        pg = PQconnectStartParams(keywords, values, 0);
    }
    free(keywords);
    free(values);
    return pg;
}

// The host libpq is at, counted from the first of the conninfo, given that
// it is at `from` or later. Hosts may share a name and port and differ only
// in `hostaddr` (one certificate name, one address per node), so an item
// whose address matches too is preferred. `from` when it cannot be told (an
// empty item, for which libpq reports the default): the hosts libpq already
// passed may then be tried again, within the same budget.
static int current_host(const PQconninfoOption* opts, PGconn* pg, int from) {
    const char* addrs = option_value(opts, "hostaddr");
    if (addrs != NULL && *addrs == '\0') addrs = NULL;
    const char* names = option_value(opts, "host");
    if (names == NULL || *names == '\0') names = addrs;
    const char* ports = option_value(opts, "port");
    int hosts = host_count(opts);
    int same_name = -1;
    for (int i = from; i < hosts; i++) {
        if (!list_item_is(names, i, PQhost(pg)) ||
            !list_item_is(ports, i, PQport(pg))) {
            continue;
        }
        if (addrs == NULL || list_item_is(addrs, i, PQhostaddr(pg))) return i;
        if (same_name < 0) same_name = i;
    }
    return same_name < 0 ? from : same_name;
}

typedef enum { CONNECT_FAILED, CONNECT_OK, CONNECT_TIMED_OUT } connect_end_t;

// Drives a started connection of `conn->pg` to its end, no later than `end`
// (`monotonic_ms`). `poll_step` is `PQresetPoll` or `PQconnectPoll`. With
// `host`, that host gets only its share of the time left, renewed each time
// libpq moves on, and `*host` follows it.
static connect_end_t drive_connect(
    native_conn_t* conn, PostgresPollingStatusType (*poll_step)(PGconn*),
    int64_t end, int* host) {
    PGconn* pg = conn->pg;
    int hosts = host != NULL ? host_count(conn->walk_opts) : 1;
    int at = -1;  // the host `deadline` is for
    struct timespec deadline;

    // libpq wants the attempt treated as if the poll function had just
    // returned PGRES_POLLING_WRITING: wait for the socket first, and call
    // it only once the socket is ready. Called early, it takes a TCP
    // connect still in progress for an established one; a refusal then
    // fails the whole attempt instead of moving on to the next address
    // (`localhost` as ::1 then 127.0.0.1, or a multi-host conninfo).
    PostgresPollingStatusType st = PGRES_POLLING_WRITING;
    while (1) {
        if (atomic_load(&conn->shutdown_requested)) return CONNECT_FAILED;

        int sock = PQsocket(pg);
        if (sock < 0) return CONNECT_FAILED;

        if (host != NULL) *host = current_host(conn->walk_opts, pg, *host);
        int now_at = host != NULL ? *host : 0;
        if (now_at != at) {
            at = now_at;
            int64_t left = end - monotonic_ms();
            if (left <= 0) return CONNECT_TIMED_OUT;
            compute_deadline(&deadline, left / (hosts - at) + 1);
        }

        short want = st == PGRES_POLLING_READING ? POLLIN : POLLOUT;
        int wait_ms = next_wait_ms(1, &deadline);
        if (wait_ms == 0) return CONNECT_TIMED_OUT;

        int rc = wait_socket(sock, want, wait_ms, NULL);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return CONNECT_FAILED;
        }
        // Shutdown-poll tick or the budget running out: still not ready,
        // and both are re-checked at the top of the loop.
        if (rc == 0) continue;

        st = poll_step(pg);
        if (st == PGRES_POLLING_OK) {
            // A fresh or reset connection is in blocking mode; the rest of
            // this file assumes non-blocking, so restore it before
            // declaring the slot healthy.
            PQsetnonblocking(pg, 1);
            replace_cancel(conn, PQgetCancel(pg));
            atomic_store(&conn->health, CONN_HEALTH_OK);
            return CONNECT_OK;
        }
        if (st == PGRES_POLLING_FAILED) return CONNECT_FAILED;
    }
}

int native_pool_worker_reset(native_conn_t* conn) {
    if (conn->pg == NULL) return 0;

    // ABI MINOR 7: the server session — and every statement prepared on
    // it — is gone from here on, whether or not the reset succeeds.
    stmt_cache_clear(&conn->stmts);
    conn->named_ready = 0;  // ABI MINOR 10: the named prefixes too
    // Behind a pooler the server connection, and so the old names, may
    // outlive this session: prepare under a new generation.
    conn->named_gen++;
    end_session(conn);

    // On failure, either way, the conn stays marked LOST and the next
    // acquire of this slot will try again.
    int64_t end = monotonic_ms() + WORKER_RESET_BUDGET_MS;
    if (conn->walk_opts == NULL) {
        if (PQresetStart(conn->pg) == 0) return 0;
        return drive_connect(conn, PQresetPoll, end, NULL) == CONNECT_OK;
    }

    int hosts = host_count(conn->walk_opts);
    for (int host = 0; host < hosts; host++) {
        PGconn* next = start_from_host(conn->walk_opts, host);
        if (next == NULL) return 0;
        // The old connection goes first, not after the new one is up: its
        // session may still hold a transaction and locks. A failed attempt
        // stays in `pg`, which is never NULL while the worker runs.
        PGconn* old = conn->pg;
        conn->pg = next;
        PQfinish(old);

        if (PQstatus(next) == CONNECTION_BAD) return 0;
        connect_end_t rc = drive_connect(conn, PQconnectPoll, end, &host);
        if (rc != CONNECT_TIMED_OUT) return rc == CONNECT_OK;
        if (monotonic_ms() >= end) return 0;
    }
    return 0;
}

// Turns a generic ABORTED into CONN_LOST when the session is gone (the
// link died, or a path gave the session up and flagged the slot), and
// reconnects the slot.
//
// The distinction matters because the two failures need different
// handling and, until MINOR 3, arrived as the same code 2: a timeout
// leaves the session intact and the next query on that conn works; a
// dead link destroys the session, poisons any open transaction, and
// every later query on that conn fails until it is reconnected.
//
// `PQstatus` is the right probe and is cheap: it reads libpq's cached
// status, it does not talk to the server.
static int64_t worker_classify_failure(native_conn_t* conn) {
    if (conn->pg == NULL) return WORKER_PORT_ABORTED;
    if (atomic_load(&conn->shutdown_requested)) {
        // The pool is closing: no point opening a fresh session to throw
        // it away. The slot is torn down after this job.
        return WORKER_PORT_ABORTED;
    }
    if (atomic_load(&conn->session_dropped)) {
        atomic_store(&conn->health, CONN_HEALTH_LOST);
    }
    if (atomic_load(&conn->health) == CONN_HEALTH_LOST) {
        // A path gave the session up with the link still up (a statement
        // that could not be fully sent or drained, results left behind).
        // Reconnect now and report the statement lost, as for a dead link:
        // reporting a plain abort would let the caller's next statement run
        // on the fresh session, in autocommit, outside the transaction it
        // was written for. k101.
        native_pool_worker_reset(conn);
        return WORKER_PORT_CONN_LOST;
    }
    if (PQstatus(conn->pg) != CONNECTION_BAD) {
        // Ordinary failure of one query — timeout, cancel, shutdown,
        // malformed dispatch. The link is fine.
        return WORKER_PORT_ABORTED;
    }

    atomic_store(&conn->health, CONN_HEALTH_LOST);

    // Best-effort reconnect, so the slot is usable again for the NEXT
    // caller. It does not rescue the query that just died: see the
    // no-retry policy on WORKER_PORT_CONN_LOST in `native_pool.h`.
    native_pool_worker_reset(conn);

    // Reported as lost whether or not the reset succeeded. What the
    // caller must know is that THIS query is gone and its transaction
    // is poisoned — and that is true either way.
    return WORKER_PORT_CONN_LOST;
}

// ─────────────────────────────────────────────────────────────────
// Worker entry point
// ─────────────────────────────────────────────────────────────────

void* native_pool_worker_main(void* arg) {
    native_conn_t* conn = (native_conn_t*)arg;

    while (1) {
        // ── 1. Wait for work or shutdown ──
        pthread_mutex_lock(&conn->slot_mutex);
        while (!conn->slot_filled &&
               !atomic_load(&conn->shutdown_requested)) {
            pthread_cond_wait(&conn->slot_cond, &conn->slot_mutex);
        }
        if (!conn->slot_filled &&
            atomic_load(&conn->shutdown_requested)) {
            pthread_mutex_unlock(&conn->slot_mutex);
            return NULL;
        }

        // Snapshot slot fields. Keep slot_filled=1 so concurrent
        // submits see "occupied" until we finish posting + clear.
        int is_pipeline = conn->is_pipeline;
        int is_params = conn->is_params;
        int is_multi_read = conn->is_multi_read;
        int is_cached = conn->is_cached;
        int32_t n_batch = conn->n_batch;
        const int32_t* batch_counts = conn->batch_n_params;
        int batch_cached = conn->batch_cached;
        int32_t n_prefix = conn->n_prefix;
        int32_t sql_count = conn->sql_count;
        int64_t port_id = conn->port_id;
        int64_t timeout_ms = conn->timeout_ms;
        char** sql = conn->sql;
        int32_t n_params = conn->n_params;
        const int32_t* param_types_snap   = conn->param_types;
        const char* const* param_vals_snap =
            (const char* const*)conn->param_values;
        const int* param_lens_snap        = conn->param_lengths;
        const int* param_fmts_snap        = conn->param_formats;
        int result_format = conn->result_format;
        pthread_mutex_unlock(&conn->slot_mutex);

        // ── 2. Execute (one of seven paths) ──
        //
        // ABI MINOR 3: a slot handed out while convalescing gets one
        // reset attempt before it runs anything. `pool_acquire` only
        // picks such a slot when no healthy one is free, so this costs
        // nothing on the happy path.
        int64_t status;
        if (atomic_load(&conn->session_dropped)) {
            // Dropped after the last job answered: this one belongs to the
            // same borrow, so it must not run on a fresh session.
            atomic_store(&conn->health, CONN_HEALTH_LOST);
            native_pool_worker_reset(conn);
            status = WORKER_PORT_CONN_LOST;
            goto notify;
        }
        if (atomic_load(&conn->health) != CONN_HEALTH_OK &&
            !native_pool_worker_reset(conn)) {
            status = WORKER_PORT_CONN_LOST;
            goto notify;
        }
        if (n_batch > 0) {
            status = execute_batch(conn, sql, n_prefix, n_batch,
                                   sql + n_prefix, batch_counts,
                                   param_types_snap, param_vals_snap,
                                   param_lens_snap, param_fmts_snap,
                                   result_format, batch_cached, timeout_ms);
        } else if (is_cached) {
            status = execute_cached(conn, sql, n_prefix, sql[n_prefix],
                                    n_params,
                                    param_types_snap,
                                    param_vals_snap,
                                    param_lens_snap,
                                    param_fmts_snap,
                                    result_format,
                                    timeout_ms);
        } else if (is_params && n_prefix > 0) {
            status = execute_prefixed_params(conn, sql, n_prefix,
                                             sql[n_prefix],
                                             n_params,
                                             param_types_snap,
                                             param_vals_snap,
                                             param_lens_snap,
                                             param_fmts_snap,
                                             result_format,
                                             timeout_ms);
        } else if (is_params) {
            status = execute_single_params(conn, sql[0],
                                           n_params,
                                           param_types_snap,
                                           param_vals_snap,
                                           param_lens_snap,
                                           param_fmts_snap,
                                           result_format,
                                           timeout_ms);
        } else if (is_multi_read) {
            status = execute_multi_read(conn, sql, sql_count, timeout_ms);
        } else if (is_pipeline) {
            status = execute_pipeline(conn, sql, sql_count, timeout_ms);
        } else {
            status = execute_single(conn, sql[0], timeout_ms);
        }

        // ── 2b. Classify the failure (ABI MINOR 3) ──
        // Distinguishing a dead link from a timeout has to happen here,
        // while `conn->pg` is still the worker's to touch.
        if (status == WORKER_PORT_ABORTED) {
            status = worker_classify_failure(conn);
        }

    notify:
        // ── 3. Clear slot FIRST — must precede the Dart-side post.
        //
        // If we posted before clearing, a fast Dart isolate could
        // receive the notification, drain the result, release the
        // conn, and have another async path re-acquire + submit on
        // the same conn — all before this worker grabs `slot_mutex`
        // to clear `slot_filled`. The second `pool_submit_query`
        // would then see `slot_filled == 1` and return 0, surfacing
        // as a spurious "libpq refused to send query" in Dart.
        // Clearing first closes the window: by the time Dart sees
        // the message, the slot is provably free.
        pthread_mutex_lock(&conn->slot_mutex);
        native_pool_free_slot_payload(conn);
        conn->slot_filled = 0;
        pthread_cond_signal(&conn->slot_cond);
        pthread_mutex_unlock(&conn->slot_mutex);

        // ── 4. Notify Dart ──
        Dart_CObject msg;
        msg.type = Dart_CObject_kInt64;
        msg.value.as_int64 = status;
        Dart_PostCObject_DL((Dart_Port)port_id, &msg);
    }
}
