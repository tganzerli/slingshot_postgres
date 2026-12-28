#!/usr/bin/env bash
# Runs the pipeline send failure suites against a throwaway build of the native
# library in which the worker's libpq send calls and PQpipelineSync can be made
# to fail (test/support/native/fault_libpq.c). The library that CMake
# builds is not affected. Needs the dev Postgres, like the suite itself.
#
#   packages/slingshot_postgres/tool/test_pipeline_send_fault.sh [dart test args]
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

pg_config="${PG_CONFIG:-$(command -v pg_config || echo /opt/homebrew/opt/libpq/bin/pg_config)}"
lib="$out/libnative_db.so"
[ "$(uname)" = Darwin ] && lib="$out/libnative_db.dylib"
flags=(-std=c11 -fPIC -O2 -Wall -D_POSIX_C_SOURCE=200809L
  -Inative/include -Inative/include/dart -I"$("$pg_config" --includedir)")

cc "${flags[@]}" -DPQsendQueryParams=fault_PQsendQueryParams \
  -DPQsendPrepare=fault_PQsendPrepare \
  -DPQsendQueryPrepared=fault_PQsendQueryPrepared \
  -DPQsendClosePrepared=fault_PQsendClosePrepared \
  -DPQpipelineSync=fault_PQpipelineSync \
  -c native/src/native_pool_worker.c -o "$out/worker.o"
cc "${flags[@]}" -shared -o "$lib" "$out/worker.o" \
  test/support/native/fault_libpq.c native/src/native_db.c \
  native/src/native_pool.c native/src/stmt_cache.c native/src/dart_api_dl.c \
  -L"$("$pg_config" --libdir)" -lpq -lpthread

SLINGSHOT_PG_FAULT_LIB=1 DART_DB_CONNECTOR_NATIVE_LIB_PATH="$lib" \
  dart test test/pipeline_send_fault_test.dart \
  test/prefixed_batch_send_fault_test.dart "$@"
