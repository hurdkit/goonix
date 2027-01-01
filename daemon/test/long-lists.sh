#!/usr/bin/env bash
# Listing the dead paths of a store takes about as long as listing the live
# ones, and reading a long list of paths which a client sends takes less: no
# time grows with the square of the number of paths.  The store holds
# LIST_PATHS paths which a root reaches and as many which none does, all of
# them empty files.  Listing the live paths is what the other two are compared
# with, on one daemon.  A time grows with whatever else the machine does, so a
# case fails only if it is over its bound in two runs one after the other.
# The client is long-lists.scm.
#
# Usage: long-lists.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/long-lists}
export LIST_PATHS=${LIST_PATHS:-40000}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

# Making so many files takes too long in a guest there.
if test "$(uname -s)" = GNU; then
  echo 'SKIP: long-lists (times are not to be held to on GNU/Hurd)'
  exit 77
fi

pid= scope=
clear_away() {
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
}
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  clear_away
  return "$status"
}
trap cleanup EXIT

"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
awk -v total="$LIST_PATHS" -v store="$fixture/store" -v quote="'" 'BEGIN {
  hash = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
  row = "insert into ValidPaths (id, path, hash, registrationTime, narSize) values (%d, " \
        quote "%s/%032d-%s" quote ", " quote "%s" quote ", 1, 1);\n"
  print "begin;"
  printf row, 1, store, 0, "root", hash
  for (i = 1; i <= total; i++) {
    printf row, i + 1, store, i, "live", hash
    printf "insert into Refs values (1, %d);\n", i + 1
    printf row, total + i + 1, store, total + i, "dead", hash
  }
  print "commit;"
}' | sqlite3 "$fixture/db/db.sqlite"
sqlite3 "$fixture/db/db.sqlite" 'select path from ValidPaths' | xargs touch
ln -s "$(sqlite3 "$fixture/db/db.sqlite" 'select path from ValidPaths where id = 1')" \
  "$fixture/var/gcroots/long-lists"

export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

over_before=
for run in first second; do
  if ! goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
      "$root/daemon/test/long-lists.scm" >"$fixture/client.log" 2>&1; then
    tail -n 20 "$fixture/client.log" "$fixture/daemon.log"
    echo "FAIL long-lists: the client did not get its answers"
    exit 1
  fi
  live=$(sed -n 's/^T live //p' "$fixture/client.log")
  over= status=0
  for entry in "dead:$((2 * live + 1000)):listing $LIST_PATHS dead paths" \
               "asked:$((live + 1000)):asking about $LIST_PATHS paths at once"; do
    name=${entry%%:*} rest=${entry#*:}
    bound=${rest%%:*} what=${rest#*:}
    ms=$(sed -n "s/^T $name //p" "$fixture/client.log")
    took="$what took $ms ms, listing the live ones $live ms"
    if test "$ms" -le "$bound"; then
      echo "PASS long-lists: $took"
    else
      over="$over $name"
      case "$over_before " in
        *" $name "*) echo "FAIL long-lists: $took: more than $bound ms, in two runs"; status=1 ;;
        *) echo "$took: more than $bound ms" ;;
      esac
    fi
  done
  if test -z "$over" || test "$run" = second; then exit "$status"; fi
  over_before=$over
done
