#!/usr/bin/env bash
# Regression: the daemon reads the version of the database's layout, and
# refuses another one than its own before it writes to the database; a new
# database gets the version, also with an empty file left beside it by a
# start which did not finish.  An empty version file is refused, as in C++.
# The client is in schema-version.scm.
#
# Usage: schema-version.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixtures=${2:-$root/.scratch/schema-version}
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

status=0
report() { # ok|not label
  if test "$1" = ok; then echo "PASS $2"; else echo "FAIL $2"; status=1; fi
}
for case in newer older corrupt empty new left; do
  fixture=$fixtures/$case
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixtures"
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache"
  rm -f "$fixture/db/db.sqlite" "$fixture/db/schema"
  case $case in
    newer) printf 8 >"$fixture/db/schema"
           expected="current store schema is version 8, but I only support 7" ;;
    older) printf 6 >"$fixture/db/schema"
           expected="uses an implausibly old schema, version 6." ;;
    corrupt) printf 'seven' >"$fixture/db/schema"
             expected="/db/schema' is corrupt" ;;
    empty) : >"$fixture/db/schema"
           expected="/db/schema' is corrupt" ;;
    new) expected= ;;
    left) : >"$fixture/db/schema.tmp"
          expected= ;;
  esac
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache"
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 600); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
  if goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/schema-version.scm" "$expected" >"$fixture/client.log" 2>&1
  then report ok "$case: what the client is told"
  else report not "$case: what the client is told"; tail -5 "$fixture/client.log"
  fi
  goonix_stop_capped "$pid" "$scope"
  pid=
  if test "$case" = new || test "$case" = left; then
    if test "$(cat "$fixture/db/schema" 2>/dev/null)" = 7
    then report ok "$case: the version is written"
    else report not "$case: the version is written"
    fi
  elif test ! -e "$fixture/db/db.sqlite"
  then report ok "$case: no database is made"
  else report not "$case: no database is made"
  fi
done
exit "$status"
