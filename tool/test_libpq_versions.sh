#!/usr/bin/env bash
# Runs the statement cache and batch suites on Linux with one binary of the
# native library against each libpq from 14 on, in throwaway containers.
# The binary is built with the newest libpq headers, as the pre-built one is, so
# this catches a call that an older libpq does not have. Needs Docker only.
#
#   packages/slingshot_postgres/tool/test_libpq_versions.sh [libnative_db.so]
#
# With a path, tests that library instead of building one: use it on the binary
# about to be released. Set DOCKER_DEFAULT_PLATFORM for another architecture.
set -euo pipefail
# Resolved before the cd: a relative path is the caller's.
prebuilt="${1:-}"
if [ -n "$prebuilt" ]; then
  [ -f "$prebuilt" ] || { echo "no such file: $prebuilt" >&2; exit 1; }
  prebuilt="$(cd "$(dirname "$prebuilt")" && pwd)/$(basename "$prebuilt")"
fi
cd "$(dirname "$0")/.."
dart_image="${SLINGSHOT_DART_IMAGE:-dart:stable}"
id="slingshot-libpq-$$"
log="$(mktemp)"
# Without it, a local image of another architecture is used with only a warning.
export DOCKER_DEFAULT_PLATFORM="${DOCKER_DEFAULT_PLATFORM:-linux/$(docker version -f '{{.Server.Arch}}')}"
cleanup() {
  docker rm -f "$id-pg" >/dev/null 2>&1 || true
  docker volume rm "$id" >/dev/null 2>&1 || true
  rm -f "$log"
}
trap cleanup EXIT

docker volume create "$id" >/dev/null
# The SDK and the package, resolved on its own: only what the two suites need.
docker run --rm -v "$PWD":/src:ro -v "$id":/w "$dart_image" bash -euc '
  cp -r /usr/lib/dart /w/sdk
  mkdir -p /w/pkg/test && cd /w/pkg
  cp -r /src/lib . && cp -r /src/native . && rm -rf native/build lib/_native
  cp /src/test/prepared_statement_cache_test.dart /src/test/batch_test.dart test/
  cat > pubspec.yaml <<Y
name: slingshot_postgres
environment: {sdk: ^3.6.0}
dependencies: {slingshot: ^1.0.0, ffi: ^2.1.0, meta: ^1.15.0}
dev_dependencies: {test: ^1.25.0}
Y
  PUB_CACHE=/w/cache dart pub get >/dev/null'

if [ -n "$prebuilt" ]; then
  docker run --rm -i -v "$id":/w debian:bookworm-slim \
    sh -c 'cat > /w/libnative_db.so' <"$prebuilt"
else
  docker run --rm -v "$id":/w postgres:18-bookworm bash -euc '
    apt-get update -qq >/dev/null
    apt-get install -y -qq --no-install-recommends cmake build-essential libpq-dev >/dev/null 2>&1
    cmake -S /w/pkg/native -B /tmp/b -DCMAKE_BUILD_TYPE=Release >/dev/null
    cmake --build /tmp/b >/tmp/b.log 2>&1 || { cat /tmp/b.log >&2; exit 1; }
    cp /tmp/b/libnative_db.so /w/'
fi

# The suites connect to localhost:5432; the runners share this network.
# log_statement shows which way evicted statements were closed.
docker run -d --name "$id-pg" -e POSTGRES_PASSWORD=123 -e POSTGRES_DB=teste \
  postgres:16-alpine -c log_statement=all >/dev/null
ready=
for _ in $(seq 60); do
  docker exec "$id-pg" pg_isready -q -h 127.0.0.1 -U postgres -d teste && ready=1 && break
  sleep 1
done
[ -n "$ready" ] || { echo "the test PostgreSQL did not start" >&2; exit 1; }

# The worker's own: Extended on an idle connection, or under its savepoint. A
# DEALLOCATE typed by a test goes as a plain statement and is not counted.
deallocs() {
  docker logs "$id-pg" 2>&1 |
    grep -cE 'execute <unnamed>: DEALLOCATE "_ss|SAVEPOINT _ss_close;DEALLOCATE' || true
}

failed=0
# The last image carries the newest libpq of the PostgreSQL project (18 or later).
for entry in 14=ubuntu:22.04 15=debian:bookworm-slim 16=ubuntu:24.04 \
  17=debian:trixie 18=postgres:18-bookworm; do
  major="${entry%%=*}"
  before="$(deallocs)"
  ok=1
  docker run --rm --network "container:$id-pg" -v "$id":/w -e "MAJOR=$major" \
    "${entry#*=}" bash -euc '
      export DEBIAN_FRONTEND=noninteractive PUB_CACHE=/w/cache PATH=/w/sdk/bin:$PATH
      dpkg -s libpq5 >/dev/null 2>&1 || {
        apt-get update -qq >/dev/null
        apt-get install -y -qq --no-install-recommends libpq5 >/dev/null 2>&1
      }
      v="$(dpkg-query -W -f "\${Version}" libpq5)"
      echo "== libpq $v"
      got="${v%%.*}"
      [ "$got" -eq "$MAJOR" ] || { [ "$MAJOR" -eq 18 ] && [ "$got" -gt 18 ]; } || {
        echo "expected libpq $MAJOR" >&2
        exit 1
      }
      # Lists every strong symbol the installed libraries do not provide. The
      # suites run even so, to show what the missing symbol does.
      rc=0
      if ldd -r /w/libnative_db.so 2>&1 | grep -E "undefined symbol|not found"; then rc=1; fi
      cd /w/pkg
      DART_DB_CONNECTOR_NATIVE_LIB_PATH=/w/libnative_db.so dart test -j 1 -r expanded \
        test/prepared_statement_cache_test.dart test/batch_test.dart || rc=1
      exit $rc' >"$log" 2>&1 || ok=0
  grep -E '^== |undefined symbol|not found|expected libpq|\[E\]' "$log" || true
  tail -n 1 "$log"
  # With a skipped test the line reads "+N ~M: All tests passed!".
  grep -Eq '\+[0-9]+: All tests passed!' "$log" || ok=0
  sent=$(($(deallocs) - before))
  if [ "$major" -ge 17 ]; then
    [ "$sent" -eq 0 ] || { echo "sent $sent DEALLOCATE, expected Close"; ok=0; }
  else
    [ "$sent" -gt 0 ] || { echo "sent no DEALLOCATE"; ok=0; }
  fi
  if [ "$ok" = 1 ]; then echo "libpq $major: ok"; else echo "libpq $major: FAILED"; failed=1; fi
done
exit "$failed"
