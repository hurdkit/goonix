#!/usr/bin/env bash
# Regression: the daemon reads the version of the database's layout, and
# refuses another one than its own before it writes to the database; a new
# database gets the version, also with an empty file left beside it by a
# start which did not finish, and with some of the tables only.  An empty
# version file is refused, as in C++.  Several daemons may start on a new
# database at once.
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

pid= scope= pids=() scopes=()
stop_all() {
  local i
  for i in "${!pids[@]}"; do goonix_stop_capped "${pids[$i]}" "${scopes[$i]}"; done
  pids=() scopes=()
}
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  stop_all
  return "$status"
}
trap cleanup EXIT

status=0
report() { # ok|not label
  if test "$1" = ok; then echo "PASS $2"; else echo "FAIL $2"; status=1; fi
}
new_store() { # NAME: a store without a database, which the variables name
  fixture=$fixtures/$1
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixtures"
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache"
  rm -f "$fixture/db/db.sqlite" "$fixture/db/schema"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache"
}
start() { # SOCKET LOG
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --no-offload --listen="$1" >"$2" 2>&1
}
ask() { # SOCKET EXPECTED LOG
  GUIX_DAEMON_SOCKET=$1 goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/schema-version.scm" "$2" >"$3" 2>&1
}
for case in newer older corrupt empty new left half; do
  new_store "$case"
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
    half) sed '/^);/q' "$root/guix/store/schema.sql" | sqlite3 "$fixture/db/db.sqlite"
          expected= ;;
  esac
  start "$GUIX_DAEMON_SOCKET" "$fixture/daemon.log"
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
  if ask "$GUIX_DAEMON_SOCKET" "$expected" "$fixture/client.log"
  then report ok "$case: what the client is told"
  else report not "$case: what the client is told"; tail -5 "$fixture/client.log"
  fi
  goonix_stop_capped "$pid" "$scope"
  pid=
  if test -z "$expected"; then
    if test "$(cat "$fixture/db/schema" 2>/dev/null)" = 7
    then report ok "$case: the version is written"
    else report not "$case: the version is written"
    fi
  elif test ! -e "$fixture/db/db.sqlite"
  then report ok "$case: no database is made"
  else report not "$case: no database is made"
  fi
done

# A daemon opens the store for each client: every one of these is the first.
together=0
for round in 1 2 3 4 5; do
  new_store together
  for i in 1 2 3 4 5 6; do
    start "$fixture/var/socket-$i" "$fixture/daemon-$i.log"
    pids+=("$GOONIX_TEST_PID") scopes+=("$GOONIX_TEST_SCOPE")
  done
  for i in 1 2 3 4 5 6; do
    for _ in $(seq 1 1200); do test -S "$fixture/var/socket-$i" && break; sleep .05; done
  done
  clients=()
  for i in 1 2 3 4 5 6; do
    ask "$fixture/var/socket-$i" "" "$fixture/client-$i.log" & clients+=("$!")
  done
  for i in "${!clients[@]}"; do
    if ! wait "${clients[$i]}"; then
      together=1; tail -n 2 "$fixture/client-$((i + 1)).log" | cut -c1-300
    fi
  done
  stop_all
done
if test "$together" = 0
then report ok "several daemons at once on a new database"
else report not "several daemons at once on a new database"
fi
exit "$status"
