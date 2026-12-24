#!/usr/bin/env bash
# H11: SIGTERM ends the daemon even while an idle session is
# connected forever, but a session with an active build is served
# to completion first.  The idle hold is the browser-sandbox shape
# (guix shell --container connected for 27h holding no work) that
# wedged the laptop daemon: herd had to SIGKILL it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
out=${1:-$root/.scratch/hs-shutdown-sigterm}
mkdir -p "$out"
fixture=$(mktemp -d /tmp/goonix-shutdown-XXXXXX)
pid= scope= idle_pid= builder_pid=
daemon_status=
cleanup() {
  status=$?
  trap - EXIT
  test -e "$fixture/release-builder" || touch "$fixture/release-builder"
  exec 9>&- 2>/dev/null || true
  if test -n "$idle_pid"; then goonix_stop_capped "$idle_pid" ""; fi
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
# The idle holder: connected, round-trips done, then no work held.
HS_SHUTDOWN_ROLE=idle goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/shutdown-sigterm.scm" >"$out/idle.log" 2>&1
idle_pid=$GOONIX_TEST_PID
for i in $(seq 1 12000); do test -e "$fixture/idle-ready" && break; kill -0 "$idle_pid"; sleep .01; done
test -e "$fixture/idle-ready" || { cat "$out/idle.log"; echo "idle holder never ready" >&2; exit 1; }
# The builder: one fifo-blocked build in flight.
HS_SHUTDOWN_ROLE=builder goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/shutdown-sigterm.scm" >"$out/builder.log" 2>&1
builder_pid=$GOONIX_TEST_PID
for i in $(seq 1 12000); do test -e "$fixture/builder-started" && break; kill -0 "$builder_pid"; sleep .01; done
test -e "$fixture/builder-started" || { cat "$out/builder.log" "$out/daemon.log"; echo "builder never started" >&2; exit 1; }
test ! -e "$fixture/idle-closed" || { echo "idle connection closed before SIGTERM (probe broken)" >&2; exit 1; }
kill -0 "$idle_pid" 2>/dev/null || { cat "$out/idle.log"; echo "idle holder died before SIGTERM (a dead holder is not a live idle session)" >&2; exit 1; }
kill -0 "$pid" 2>/dev/null || { cat "$out/daemon.log"; echo "daemon launcher already gone before SIGTERM (setup failure, not a drain result)" >&2; exit 1; }
printf 'H11 setup: idle session held, build in flight\n'
# SIGTERM the daemon launcher (timeout forwards it to the daemon).
kill -TERM "$pid"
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
# Now the daemon must exit promptly despite the idle session, by
# the signal (128+15), and the idle client must see the close.
exited=
for i in $(seq 1 6000); do
  if ! kill -0 "$pid" 2>/dev/null; then exited=1; break; fi
  sleep .01
done
test -n "$exited" || { echo "daemon did not exit within 60s after the build finished (idle session still connected?)" >&2; exit 1; }
wait "$pid" 2>/dev/null || daemon_status=$?
case "$daemon_status" in
  143) ;;
  *) echo "daemon exit status $daemon_status, expected 143 (killed by SIGTERM, endBySignal)" >&2; exit 1;;
esac
for i in $(seq 1 6000); do test -e "$fixture/idle-closed" && break; sleep .01; done
test -e "$fixture/idle-closed" || { cat "$out/idle.log"; echo "idle client never saw the connection close" >&2; exit 1; }
test -z "$(find "$fixture/var/temproots" -mindepth 1 -maxdepth 1 -type f -print -quit 2>/dev/null)" || { echo "stale temporary roots after shutdown" >&2; exit 1; }
test -z "$(find "$fixture/store" -name '*.lock' -print -quit 2>/dev/null)" || { echo "stale lock files after shutdown" >&2; exit 1; }
printf 'H11 SIGTERM drains busy work, closes idle sessions, exits by signal: PASS\n'
