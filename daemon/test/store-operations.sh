#!/usr/bin/env bash
# Usage: bash store-operations.sh [DAEMON] [PARENT]
# Each run has its own database, roots and socket.
set -euo pipefail
root=$(readlink -f "$(dirname "$0")/../..")
daemon=${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}
base=${2:-$root/.scratch/operations}
. "$root/daemon/test/lib.sh"
mkdir -p "$base"
fixture=$(mktemp -d "$base/test.XXXXXXXX")
mkdir -p "$fixture"/{store,db,var/gcroots,var/profiles,var/temproots,etc,cache}
export GUILE_AUTO_COMPILE=0
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/socket"
export GUIX_LOG_DIRECTORY="$fixture/log" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
export TEST_DIRECTORY="$fixture"
sqlite3 "$fixture/db/db.sqlite" < "$root/guix/store/schema.sql"
printf 7 > "$fixture/db/schema"
# The daemon signs the records of content-addressed builds.
cp "$root/tests/keys/openpgp/signing-key."{sec,pub} "$fixture/etc/"
chmod 400 "$fixture/etc/signing-key.sec"
cp "$root/daemon/test/store-operations-helper.sh" "$fixture/helper"
chmod +x "$fixture/helper"
: > "$fixture/sync"
shim=${GOONIX_TEST_SYNC_SHIM:-$fixture/sync.so}
if test -z "${GOONIX_TEST_SYNC_SHIM:-}"; then
  goonix_run_capped "${CC:-cc}" -shared -fPIC -o "$shim" \
    "$root/daemon/test/store-operations-sync.c"
fi
goonix_start_capped "$root/pre-inst-env" env GUIX="$fixture/helper" \
  GOONIX_TEST_SYNC="$fixture/sync" LD_PRELOAD="$shim" "$daemon" \
  --disable-chroot --no-offload --cache-failures --substitute-urls=file:///offline \
  --lose-logs --listen="$GUIX_DAEMON_SOCKET" \
  > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
cleanup() {
  result=$?
  trap - EXIT
  goonix_stop_capped "$pid" "$scope"
  if test "$result" != 0; then tail -50 "$fixture/daemon.log"; fi
  exit "$result"
}
trap cleanup EXIT
for i in $(seq 1 600); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid"
  sleep .05
done
test -S "$GUIX_DAEMON_SOCKET"
status=0
for suite in store-operations build-operations; do
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/$suite.scm" || status=1
done
exit "$status"
