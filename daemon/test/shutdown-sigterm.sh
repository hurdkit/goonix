#!/usr/bin/env bash
# H11: SIGTERM ends the daemon even while an idle session is connected
# forever, but a session with an active build is served to completion first,
# and one without work is kept for 30 s from its last operation.  The idle
# hold is the browser-sandbox shape (guix shell --container connected for 27h
# holding no work) that wedged the laptop daemon: herd had to SIGKILL it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
out=${1:-$root/.scratch/hs-shutdown-sigterm}
mkdir -p "$out"
fixture=$(mktemp -d /tmp/goonix-shutdown-XXXXXX)
pid= scope= idle_pid= recent_pid= builder_pid=
daemon_status=
cleanup() {
  status=$?
  trap - EXIT
  test -e "$fixture/release-builder" || touch "$fixture/release-builder"
  exec 9>&- 2>/dev/null || true
  if test -n "$idle_pid"; then goonix_stop_capped "$idle_pid" ""; fi
  if test -n "$recent_pid"; then goonix_stop_capped "$recent_pid" ""; fi
  if test -n "$builder_pid"; then goonix_stop_capped "$builder_pid" ""; fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || true; fi
  if test "$status" -ne 0; then cp -a "$fixture" "$out/fixture"; fi
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture" 2>/dev/null || true
  return "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/s"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export HS_SHUTDOWN_FIXTURE="$fixture" GUILE_AUTO_COMPILE=0
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY"
mkfifo "$fixture/tick"
exec 9<>"$fixture/tick"
# The daemon runs under a plain timeout (not the capped launcher)
# so this script can wait() it and observe the exit-by-signal
# status endBySignal is required to produce; timeout forwards
# SIGTERM to the daemon and re-raises it on itself (status 143).
timeout 900 "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --listen="$GUIX_DAEMON_SOCKET" >"$out/daemon.log" 2>&1 &
pid=$! scope=
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/seed-restore.scm" >"$out/seed.log" 2>&1
# A holder of a connection without work: ROLE.
hold() {
  HS_SHUTDOWN_ROLE=$1 goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/shutdown-sigterm.scm" >"$out/$1.log" 2>&1
  local holder=$GOONIX_TEST_PID i
  for i in $(seq 1 12000); do test -e "$fixture/$1-ready" && break; kill -0 "$holder"; sleep .01; done
  test -e "$fixture/$1-ready" || { cat "$out/$1.log"; echo "$1 holder never ready" >&2; exit 1; }
}
# One which will have been idle for long when the signal comes.
hold idle
idle_pid=$GOONIX_TEST_PID
idle_since=$SECONDS
# The builder: one fifo-blocked build in flight.
HS_SHUTDOWN_ROLE=builder goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/shutdown-sigterm.scm" >"$out/builder.log" 2>&1
builder_pid=$GOONIX_TEST_PID
for i in $(seq 1 12000); do test -e "$fixture/builder-started" && break; kill -0 "$builder_pid"; sleep .01; done
test -e "$fixture/builder-started" || { cat "$out/builder.log" "$out/daemon.log"; echo "builder never started" >&2; exit 1; }
while test $((SECONDS - idle_since)) -lt 32; do sleep 1; done
# And one whose last operation is just before the signal.
hold recent
recent_pid=$GOONIX_TEST_PID
for name in idle recent; do
  test ! -e "$fixture/$name-closed" || { echo "$name connection closed before SIGTERM (probe broken)" >&2; exit 1; }
done
kill -0 "$idle_pid" 2>/dev/null || { cat "$out/idle.log"; echo "idle holder died before SIGTERM (a dead holder is not a live idle session)" >&2; exit 1; }
kill -0 "$recent_pid" 2>/dev/null || { cat "$out/recent.log"; echo "recent holder died before SIGTERM" >&2; exit 1; }
kill -0 "$pid" 2>/dev/null || { cat "$out/daemon.log"; echo "daemon launcher already gone before SIGTERM (setup failure, not a drain result)" >&2; exit 1; }
printf 'H11 setup: idle sessions held, build in flight\n'
# SIGTERM the daemon launcher (timeout forwards it to the daemon).
kill -TERM "$pid"
stopped_at=$SECONDS
# The long idle session goes at once, the other one stays.
for i in $(seq 1 1000); do test -e "$fixture/idle-closed" && break; sleep .01; done
test -e "$fixture/idle-closed" || { cat "$out/idle.log" "$out/daemon.log"; echo "a session idle for long was not closed at the signal" >&2; exit 1; }
test ! -e "$fixture/recent-closed" || { echo "a session which had just asked was closed at the signal" >&2; exit 1; }
printf 'H11 a session idle for long is closed at the signal: PASS\n'
sleep 1
kill -0 "$pid" || { echo "daemon exited while a build was in flight" >&2; exit 1; }
grep -q "caught signal" "$out/daemon.log" || { echo "daemon did not log the stop request" >&2; exit 1; }
# New clients are refused while stopping.
if timeout 60 "$root/pre-inst-env" guile --no-auto-compile -c \
     '(use-modules (guix store)) (open-connection (getenv "GUIX_DAEMON_SOCKET"))' \
     2>/dev/null; then
  echo "daemon accepted a new client while stopping" >&2
  exit 1
fi
printf 'H11 draining: daemon alive, new clients refused\n'
# Let the build finish; the daemon must serve it to completion.
touch "$fixture/release-builder"
for i in $(seq 1 12000); do test -e "$fixture/builder-done" && break; kill -0 "$builder_pid"; sleep .01; done
test -e "$fixture/builder-done" || { cat "$out/builder.log"; echo "active build was not served to completion" >&2; exit 1; }
builder_output=$(cat "$fixture/builder-output")
test -f "$builder_output" || { echo "builder output missing after drain: $builder_output" >&2; exit 1; }
grep -q "@ build-succeeded" "$out/builder.log" || { cat "$out/builder.log"; echo "no @ build-succeeded trace for the drained build" >&2; exit 1; }
if grep -q "@ build-failed" "$out/builder.log"; then cat "$out/builder.log"; echo "@ build-failed seen for the drained build" >&2; exit 1; fi
printf 'H11 active build completed during drain\n'
# The build is over.  The session which had just asked is kept for the rest
# of its 30 s, and then the daemon must exit despite it, by the signal
# (128+15), and its client must see the close.
while test $((SECONDS - stopped_at)) -lt 15; do sleep 1; done
kill -0 "$pid" 2>/dev/null || { cat "$out/daemon.log"; echo "daemon exited before the idle limit" >&2; exit 1; }
test ! -e "$fixture/recent-closed" || { echo "a session was closed before the idle limit" >&2; exit 1; }
exited=
while test $((SECONDS - stopped_at)) -lt 60; do
  if ! kill -0 "$pid" 2>/dev/null; then exited=1; break; fi
  sleep .1
done
test -n "$exited" || { echo "daemon did not exit within 60s of the signal (idle session still connected?)" >&2; exit 1; }
wait "$pid" 2>/dev/null || daemon_status=$?
case "$daemon_status" in
  143) ;;
  *) echo "daemon exit status $daemon_status, expected 143 (killed by SIGTERM, endBySignal)" >&2; exit 1;;
esac
for i in $(seq 1 6000); do test -e "$fixture/recent-closed" && break; sleep .01; done
test -e "$fixture/recent-closed" || { cat "$out/recent.log"; echo "idle client never saw the connection close" >&2; exit 1; }
printf 'H11 a session just idle is closed after the limit and the daemon ends: PASS\n'
test -z "$(find "$fixture/var/temproots" -mindepth 1 -maxdepth 1 -type f -print -quit 2>/dev/null)" || { echo "stale temporary roots after shutdown" >&2; exit 1; }
test -z "$(find "$fixture/store" -name '*.lock' -print -quit 2>/dev/null)" || { echo "stale lock files after shutdown" >&2; exit 1; }
printf 'H11 SIGTERM drains busy work, closes idle sessions, exits by signal: PASS\n'
