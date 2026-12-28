#!/usr/bin/env bash
# Regression: the log of a build whose goal is stopped from outside is closed,
# and is then a whole compressed file.  A goal is stopped that way when its
# client goes, and when another goal of its request fails.
#
# In the first case a process which has left the builder's group goes on
# writing, so that output still arrives for a log which is closed.
#
# Usage: build-log-close.sh [DAEMON]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0
fixture=$(mktemp -d /tmp/goonix-log-close-XXXXXX)
pid= scope= client= client_scope=
cleanup() {
  status=$?
  trap - EXIT
  touch "$fixture/signal/release" 2>/dev/null || true
  if test -n "$client"; then goonix_stop_capped "$client" "$client_scope"; fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture"
  return "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache" LOG_SIGNAL="$fixture/signal"
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY" \
  "$fixture/etc" "$fixture/cache" "$fixture/signal"
mkfifo "$fixture/signal/tick"

goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot \
  --no-substitutes --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 2400); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

start_client() { # step
  goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/build-log-close.scm" "$1" >"$fixture/$1.log" 2>&1
  client=$GOONIX_TEST_PID client_scope=$GOONIX_TEST_SCOPE
}
await() { # what test...
  local what=$1 i
  shift
  for i in $(seq 1 1200); do
    if "$@"; then return 0; fi
    kill -0 "$client" 2>/dev/null || break
    sleep .05
  done
  echo "FAIL no $what"
  tail -n 20 "$fixture"/*.log | cut -c1-200
  exit 1
}
failures=0
# The descriptors of any process which are open on the log of NAME.
open_log() {
  ls -l /proc/[0-9]*/fd 2>/dev/null | grep -F -- "-> $GUIX_LOG_DIRECTORY/" |
    grep -F -- "-$1.drv" || true
}
closed() { # case name line
  local i log held= before=$failures checked="the log is closed and whole"
  # Without descriptor links, wait for the gzip trailer within the same
  # polling budget. Check the complete contents below in either case.
  if [[ $(uname -s) == GNU && ! -d /proc/self/fd ]]; then
    for i in $(seq 1 200); do
      log=$(find "$GUIX_LOG_DIRECTORY" -name "*-$2.drv.gz")
      if test -n "$log" && gzip -t "$log" 2>/dev/null; then break; fi
      sleep .05
    done
    checked="the compressed log is whole"
    echo "SKIP: no descriptor links for $2, checking compressed contents"
  else
    for i in $(seq 1 200); do
      held=$(open_log "$2")
      test -z "$held" && break
      sleep .05
    done
  fi
  log=$(find "$GUIX_LOG_DIRECTORY" -name "*-$2.drv.gz")
  if test -n "$held"; then
    echo "FAIL $1: the log is still open: ${held##*-> }"
    failures=$((failures + 1))
  fi
  if ! gzip -dc "$log" >"$fixture/$2.text" 2>/dev/null; then
    echo "FAIL $1: the log is not a whole compressed file"
    failures=$((failures + 1))
  elif ! grep -qx "$3" "$fixture/$2.text"; then
    echo "FAIL $1: the log does not hold what the builder wrote"
    failures=$((failures + 1))
  fi
  test "$failures" != "$before" || echo "PASS $1: $checked"
}

start_client gone
await "output of the builder" grep -q 'first line of gone' "$fixture/gone.log"
await "writer beside the builder" test -s "$fixture/signal/writer.pid"
goonix_stop_capped "$client" "$client_scope"
client=
builder=$(cat "$fixture/signal/gone.pid") writer=$(cat "$fixture/signal/writer.pid")
for i in $(seq 1 1200); do kill -0 "$builder" 2>/dev/null || break; sleep .05; done
! kill -0 "$builder" 2>/dev/null || { echo "FAIL the builder of the client that went is still there"; exit 1; }
closed "the client went" gone "first line of gone"
# It writes far more than a pipe holds, so it goes on only while it is read.
if [[ $(uname -s) == GNU && ! -r /proc/$writer/io ]]; then
  # Count completed writes in the writer when procfs has no byte counter.
  : > "$fixture/signal/written"
  touch "$fixture/signal/count"
  written() { wc -c < "$fixture/signal/written"; }
else
  written() { sed -n 's/^wchar: //p' "/proc/$writer/io" 2>/dev/null || echo 0; }
fi
sleep 1
before=$(written)
sleep 1
after=$(written)
if test "${after:-0}" -gt "${before:-0}"; then
  echo "PASS output still arrives from a process which left the builder's group"
else
  echo "FAIL no output arrives any more: $before then $after bytes"
  failures=$((failures + 1))
fi

# While that process goes on writing.
start_client others
if wait "$client"; then
  echo "PASS later clients receive only their own replies"
else
  echo "FAIL a later client receives something else"
  tail -n 20 "$fixture/others.log" | cut -c1-200
  failures=$((failures + 1))
fi
client=

start_client sibling
await "failure of the request" test -e "$fixture/signal/failed"
closed "another goal failed" stopped "first line of stopped"
touch "$fixture/signal/release"
wait "$client" || { echo "FAIL the second client"; tail -20 "$fixture/sibling.log"; failures=$((failures + 1)); }
client=

# The daemon goes on as before.
kill -0 "$pid" || { echo "FAIL the daemon has ended"; tail -20 "$fixture/daemon.log"; exit 1; }
start_client after
wait "$client" || { echo "FAIL a later build"; tail -20 "$fixture/after.log"; failures=$((failures + 1)); }
client=
closed "a build which ends" after "first line of after"

test "$failures" = 0 || { echo "$failures failed"; exit 1; }
