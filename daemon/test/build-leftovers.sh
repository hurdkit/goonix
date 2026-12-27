#!/usr/bin/env bash
# Regression: a sandboxed build, however it ends, leaves nothing in
# STATE/build but the build directory that --keep-failed asks for; a daemon
# removes at its start what a killed one left, unless a build that outlived it
# still uses it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/build-leftovers}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/signal"
mkfifo "$fixture/signal/tick"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache" LEFTOVERS_SIGNAL="$fixture/signal"
builds="$fixture/var/build"
pid= scope= others=()
cleanup() {
  status=$?
  trap - EXIT
  test "$status" -eq 0 || say_why
  # A builder that outlived its daemon ends when it is released.
  for step in running cancel orphan timeout; do : >"$fixture/signal/release-$step"; done
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  for other in "${others[@]}"; do kill "$other" 2>/dev/null || true; done
  return "$status"
}
trap cleanup EXIT

start_daemon() {
  rm -f "$GUIX_DAEMON_SOCKET"
  goonix_start_capped "$root/pre-inst-env" "$daemon" --no-substitutes --no-offload \
    --chroot-directory="$fixture/signal" --listen="$GUIX_DAEMON_SOCKET" \
    >>"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  started=$SECONDS
  for i in $(seq 1 2400); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
}
stop_daemon() { goonix_stop_capped "$pid" "$scope"; pid=; }
daemon_process() {
  local p
  if test "$(uname -s)" = GNU; then
    p=$(pgrep -P "$pid") || return 1
    [[ $p =~ ^[0-9]+$ ]] || return 1
    grep -Fq -- "--listen=$GUIX_DAEMON_SOCKET" "/proc/$p/cmdline" || return 1
    echo "$p"
    return
  fi
  for p in $(pgrep -f -- "--listen=$GUIX_DAEMON_SOCKET"); do
    if test "$(cat "/proc/$p/comm" 2>/dev/null)" = guix-daemon; then echo "$p"; fi
  done
}
client() { goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/build-leftovers.scm" "$1"; }
wait_for() { # what command...
  local what=$1 i; shift
  for i in $(seq 1 4800); do "$@" && return 0; sleep .05; done
  echo "$what did not happen"
  daemon_says
  return 1
}
# Is a builder of STEP running?
building() { pgrep -f -- "-leftovers-$1\.sh" >/dev/null; }
ended() { ! building "$1"; }

failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); daemon_says; }
# The daemon runs under a time limit: say how far into it a step ends, and,
# where a failure finds the daemon gone, what ended it.
reaped=
mark() { echo "  $1: $((SECONDS - started)) s of the daemon's $GOONIX_TEST_TIMEOUT s"; }
daemon_says() {
  test -n "$pid" && test "$pid" != "$reaped" || return 0
  kill -0 "$pid" 2>/dev/null && return 0
  local status=0
  wait "$pid" 2>/dev/null || status=$?
  reaped=$pid
  if test $status = 124
  then echo "the daemon's time is up: its $GOONIX_TEST_TIMEOUT s have ended"
  else echo "the daemon has ended with status $status"
  fi
}
# Where set -e ends the test, nothing has been said: the limit also ends the
# programs which this script waits for.
say_why() {
  test -n "${started:-}" || return 0
  local i
  echo "the test ends with status $status, $((SECONDS - started)) s into the daemon's $GOONIX_TEST_TIMEOUT s"
  if test "$status" -eq 124; then echo "a program of the test has run for its $GOONIX_TEST_TIMEOUT s and was ended"; fi
  # A daemon whose time is up ends once its last client is gone.
  for i in $(seq 1 40); do test -n "$pid" && kill -0 "$pid" 2>/dev/null || break; sleep .05; done
  daemon_says
}
listing() { if test -d "$builds"; then find "$builds" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort; fi; }
empty_builds() {
  if test -d "$builds"; then
    chmod -R u+rwX "$builds"
    find "$builds" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  fi
}
expect_nothing_left() { # step
  local left; left=$(listing)
  mark "$1"
  if test -n "$left"; then fail "$1: left behind:" $left; else echo "PASS $1: nothing left behind"; fi
  empty_builds
}

start_daemon
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/seed-restore.scm" >"$fixture/seed.log" 2>&1

for step in succeed fail timeout setup; do
  client "$step" >"$fixture/$step.log" 2>&1 || { fail "$step: the client failed"; tail -5 "$fixture/$step.log"; }
  expect_nothing_left "$step"
done

# --keep-failed keeps the build directory, and that alone.
client keep >"$fixture/keep.log" 2>&1 || { fail "keep: the client failed"; tail -5 "$fixture/keep.log"; }
left=$(listing)
if test "$(echo "$left" | grep -c .)" = 1 && test "${left#goonix-build-}" != "$left"
then echo "PASS keep: the build directory alone"
else fail "keep: left:" $left; fi
empty_builds

# The client is killed in the middle of the build.
client cancel >"$fixture/cancel.log" 2>&1 || true
wait_for "the end of the cancelled builder" ended cancel || fail "cancel: the builder runs on"
for i in $(seq 1 1200); do test -z "$(listing)" && break; sleep .05; done
expect_nothing_left cancel

# The daemon is killed in the middle of a build, which goes on without it.
client orphan >"$fixture/orphan.log" 2>&1 &
orphan=$!
wait_for "the builder's start" test -e "$fixture/signal/started-orphan"
if test "$(uname -s)" = GNU; then
  echo "SKIP: live sandbox and plan (the Hurd daemon runs builders directly)"
  used=$(listing | sed -n '/^goonix-build-/p')
  if test -z "$used"; then fail "orphan: missing active build directory"; fi
else
  used=$(listing | grep '^goonix-sandbox-')
fi
victims=$(daemon_process)
test -n "$victims"
mapfile -t processes <<< "$victims"
kill -9 "${processes[@]}"
wait "$orphan" || true
stop_daemon_launcher=$pid
wait "$stop_daemon_launcher" 2>/dev/null || true
reaped=$stop_daemon_launcher
first_scope=$scope
building orphan || fail "orphan: the builder ended with its daemon"
# Names of daemons that are gone, of one that runs, and others.
mkdir -p "$builds/goonix-sandbox-999999999-1-0/tmp"
: >"$builds/goonix-sandbox-999999999-1-0.plan"
: >"$builds/goonix-sandbox-999999998-1-7.plan"
sleep 1000 & others+=($!)
: >"$builds/goonix-sandbox-$!-1-0.plan"
# A process that goes by a daemon's name and only waits.  Not sleep: a
# coreutils that is one program for all its commands takes the command from
# the name that it is run by, and ends at once under another one.
mkfifo "$fixture/stand-in"
(exec -a guix-daemon bash -c 'read -r -t 1000 <>"$0"' "$fixture/stand-in") & others+=($!)
live=$!
: >"$builds/goonix-sandbox-$live-1-0.plan"
mkdir "$builds/goonix-build-999999999-1-0"
: >"$builds/unrelated"
start_daemon
kept=$(listing)
expected=$( (if test -n "$used"; then echo "$used"; fi; echo "goonix-build-999999999-1-0"; listing | grep '^goonix-build-' || true
             echo "goonix-sandbox-$live-1-0.plan"; echo unrelated) | grep . | sort -u)
if test "$kept" = "$expected"; then echo "PASS orphan: the used directory and the live names kept, the rest removed"
else fail "orphan: kept:" $kept "-- expected:" $expected; fi
: >"$fixture/signal/release-orphan"
wait_for "the end of the orphaned builder" ended orphan
stop_daemon
if test -n "$first_scope"; then systemctl --user stop "$first_scope" 2>/dev/null || true; fi
start_daemon
left=$(listing | grep '^goonix-sandbox-' | grep -v "^goonix-sandbox-$live-" || true)
if test -n "$left"; then fail "orphan ended: left behind:" $left
elif test "$(uname -s)" = GNU; then echo "SKIP: orphan sandbox removal (no sandbox on the Hurd)"
else echo "PASS orphan ended: its sandbox removed"; fi
stop_daemon

echo "build leftovers: $failures failures"
test "$failures" = 0
echo "build leftovers: PASS"
