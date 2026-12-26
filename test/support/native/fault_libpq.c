// Test only. Linked into a throwaway build by
// tool/test_pipeline_send_fault.sh, which compiles native_pool_worker.c with
// PQsendQueryParams and PQpipelineSync redirected here. It stands in for the
// failures libpq cannot be made to report on a healthy link (out of memory
// while building a message): nothing is queued and 0 is returned.
//
// A statement containing "fault:send" fails to be sent. One containing
// "fault:sync" is sent, and the next Sync on its connection fails.

#include <stddef.h>
#include <string.h>

#include <libpq-fe.h>

// One worker thread per connection, so a thread-local is per connection.
static _Thread_local PGconn* fail_sync_on = NULL;

int fault_PQsendQueryParams(PGconn* conn, const char* command, int nParams,
                            const Oid* paramTypes,
                            const char* const* paramValues,
                            const int* paramLengths, const int* paramFormats,
                            int resultFormat) {
    if (command != NULL && strstr(command, "fault:send") != NULL) return 0;
    int rc = PQsendQueryParams(conn, command, nParams, paramTypes, paramValues,
                               paramLengths, paramFormats, resultFormat);
    if (rc == 1 && command != NULL && strstr(command, "fault:sync") != NULL) {
        fail_sync_on = conn;
    }
    return rc;
}

int fault_PQpipelineSync(PGconn* conn) {
    if (conn == fail_sync_on) {
        fail_sync_on = NULL;
        return 0;
    }
    return PQpipelineSync(conn);
}
