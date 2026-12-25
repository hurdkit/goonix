#!/usr/bin/env bash
# Regression: a build whose outputs the database cannot take is no failed
# build: with --cache-failures it is not remembered, and runs again once the
# database can.  A trigger which refuses the output stands for a database
# which cannot.  The client is in own-failures.scm.
#
# Usage: own-failures.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/own-failures}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$(dirname "$fixture")"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --cache-failures --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 600); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
client() {
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/own-failures.scm" "$1" >"$fixture/client-$1.log" 2>&1 || status=1
  grep -E '^(PASS|FAIL) |^  ' "$fixture/client-$1.log" ||
    { status=1; tail -30 "$fixture/client-$1.log"; }
  if grep -q '^FAIL ' "$fixture/client-$1.log"; then status=1; fi
}
sql() {
  sqlite3 -cmd ".timeout 20000" "$fixture/db/db.sqlite" "$1"
}
sql "create trigger refuse before insert on ValidPaths
  when new.path like '%-refused' begin select raise(abort, 'refused by the test'); end;"
client refused
sql "drop trigger refuse;"
client again
if test "$status" -ne 0; then tail -20 "$fixture/daemon.log" >&2; fi
exit "$status"
