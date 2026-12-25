#!/usr/bin/env bash
# Regression: a client which registers items in the store database itself,
# as `guix offload' does, leaves the daemon able to serve.  The Hurd's SQLite
# has no shared memory, and a database left in write-ahead-log mode locked
# every later connection out.  Elsewhere SQLite reads such a database, and
# there is nothing to test.  The client is in database-wal-client.scm.
#
# Usage: database-wal-client.sh [DAEMON] [FIXTURE]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
if test "$(uname -s)" != GNU; then
  echo "SKIP: this SQLite reads a database in write-ahead-log mode"
  exit 77
fi
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/database-wal-client}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-900} GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$fixture/store" "$fixture/db" "$fixture/etc" "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

pid= scope=
stop() {
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; pid=; fi
  rm -f "$GUIX_DAEMON_SOCKET"
}
trap 'status=$?; trap - EXIT; stop; exit "$status"' EXIT
start() {
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do
    test -S "$GUIX_DAEMON_SOCKET" && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep .1
  done
  return 1
}
client() {
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/database-wal-client.scm" "$@" >"$fixture/client.log" 2>&1
}
# The versions needed to write and to read: 1 is a rollback journal, 2 the log.
mode() { od -An -tu1 -j18 -N2 "$fixture/db/db.sqlite" | tr -d ' \n'; }

status=0
check() { # label command...
  local label=$1
  shift
  if "$@"; then echo "PASS $label"
  else echo "FAIL $label"; status=1; tail -n 5 "$fixture/client.log" "$fixture/daemon.log"
  fi
}
said() { grep -q "was in write-ahead-log mode" "$fixture/daemon.log"; }

start
check "the daemon serves a new database" client ask
check "a client registers an item" client register default one
check "which leaves a rollback journal" test "$(mode)" = 11
check "and the daemon finds the item" client ask one

check "a client turns write-ahead logging on" client turn-on two
check "the daemon says that it set it back" said
check "and the journal is a rollback one again" test "$(mode)" = 11

client register killed three || true
check "a killed writer leaves its log" test -s "$fixture/db/db.sqlite-wal"
check "and the database in that mode" test "$(mode)" = 22
check "what it registered is there for the daemon" client ask one two three

stop
check "a client registers with no daemon" client register wal four
check "the database is in write-ahead-log mode" test "$(mode)" = 22
mkdir "$fixture/db/db.sqlite-wal"
check "a daemon which cannot set it back does not start" eval '! start'
check "and says why" grep -q "setting it back failed" "$fixture/daemon.log"
stop
rmdir "$fixture/db/db.sqlite-wal"
check "a daemon starts" start
check "and has set it back before any client" said
check "with a rollback journal" test "$(mode)" = 11
check "every item is there" client ask one two three four
exit "$status"
