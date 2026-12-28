// Test only. Linked into a throwaway build by
// tool/test_pipeline_send_fault.sh, which compiles native_pool_worker.c with
// libpq's send functions redirected here. It stands in for the failures libpq
// cannot be made to report on a healthy link (out of memory while building a
// message): nothing is queued and 0 is returned.
//
// Markers in a statement's text:
//   fault:send        it fails to be sent (Extended or Prepare).
//   fault:reprepare   its second Prepare on the connection fails.
//   fault:sync        it is sent, and the next Sync on its connection fails.
//   fault:arm-commit  it is sent, and the next COMMIT fails.
//   fault:arm-reset   once its job is synced, the next RESET ALL fails.
//   fault:arm-exec    once its job is synced, the second execution of a
//                     prepared statement fails.
//   fault:arm-close   once its job is synced, the second close of a prepared
//                     statement fails.

#include <stddef.h>
#include <string.h>

#include <libpq-fe.h>

// One worker thread per connection, so a thread-local is per connection.
static _Thread_local PGconn* fail_sync_on = NULL;
static _Thread_local int commit_armed = 0;
static _Thread_local int reset_pending = 0, reset_armed = 0;
// Countdowns: the call that brings one to 0 fails.
static _Thread_local int exec_pending = 0, exec_countdown = 0;
static _Thread_local int close_pending = 0, close_countdown = 0;
static _Thread_local int reprepares = 0;

static int has(const char* command, const char* marker) {
    return command != NULL && strstr(command, marker) != NULL;
}

static int countdown_hits(int* countdown) {
    return *countdown > 0 && --*countdown == 0;
}

static int injected(const char* command) {
    if (has(command, "fault:send")) return 1;
    if (reset_armed && command != NULL && strcmp(command, "RESET ALL") == 0) {
        reset_armed = 0;
        return 1;
    }
    return 0;
}

static void arm(PGconn* conn, const char* command) {
    if (has(command, "fault:sync")) fail_sync_on = conn;
    if (has(command, "fault:arm-commit")) commit_armed = 1;
    if (has(command, "fault:arm-reset")) reset_pending = 1;
    if (has(command, "fault:arm-exec")) exec_pending = 1;
    if (has(command, "fault:arm-close")) close_pending = 1;
}

int fault_PQsendQueryParams(PGconn* conn, const char* command, int nParams,
                            const Oid* paramTypes,
                            const char* const* paramValues,
                            const int* paramLengths, const int* paramFormats,
                            int resultFormat) {
    if (injected(command)) return 0;
    if (commit_armed && command != NULL && strcmp(command, "COMMIT") == 0) {
        commit_armed = 0;
        return 0;
    }
    int rc = PQsendQueryParams(conn, command, nParams, paramTypes, paramValues,
                               paramLengths, paramFormats, resultFormat);
    if (rc == 1) arm(conn, command);
    return rc;
}

int fault_PQsendPrepare(PGconn* conn, const char* stmtName, const char* query,
                        int nParams, const Oid* paramTypes) {
    if (injected(query)) return 0;
    if (has(query, "fault:reprepare") && ++reprepares == 2) return 0;
    int rc = PQsendPrepare(conn, stmtName, query, nParams, paramTypes);
    if (rc == 1) arm(conn, query);
    return rc;
}

int fault_PQsendQueryPrepared(PGconn* conn, const char* stmtName, int nParams,
                              const char* const* paramValues,
                              const int* paramLengths, const int* paramFormats,
                              int resultFormat) {
    if (countdown_hits(&exec_countdown)) return 0;
    return PQsendQueryPrepared(conn, stmtName, nParams, paramValues,
                               paramLengths, paramFormats, resultFormat);
}

#ifdef LIBPQ_HAS_CLOSE_PREPARED
int fault_PQsendClosePrepared(PGconn* conn, const char* stmtName) {
    if (countdown_hits(&close_countdown)) return 0;
    return PQsendClosePrepared(conn, stmtName);
}
#endif

int fault_PQpipelineSync(PGconn* conn) {
    if (conn == fail_sync_on) {
        fail_sync_on = NULL;
        return 0;
    }
    if (reset_pending) reset_armed = 1;
    if (exec_pending) exec_countdown = 2;
    if (close_pending) close_countdown = 2;
    reset_pending = exec_pending = close_pending = 0;
    return PQpipelineSync(conn);
}
