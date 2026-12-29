#!/usr/bin/env bash
# A long collection must neither block new clients nor outlive its
# client.  One Haskell daemon over COL_SEED_N seeded dead paths:
#   1. watcher (one process, one connection opened BEFORE the
#      collection) prints "connected", then polls a fixed sample (every
#      37th seeded path) until one is invalid: the collection has
#      started.  If the collection ends before that, FAIL with a clear
#      line (window too small).
#   2. a NEW connection's valid-path? and add-text-to-store must answer
#      promptly WHILE the collection is still running ("still
#      collecting" = collecting client alive, no result line printed,
#      and a sampled path still valid; the probe prints its verdict and
#      the harness prints the client facts).
#   3. SIGKILL the collecting client; the orphaned collection must stop
#      (most seeded paths remain; a bounded collection returns promptly
#      on a new connection).
# Every probe runs under timeout.  FAILS at the parent, PASSES after.
# Usage: collector-inuse.sh DAEMON [OUTDIR]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:?Haskell daemon required}
out=${2:-$root/.scratch/collector-inuse}
mkdir -p "$out"
find "$out" -mindepth 1 -maxdepth 1 -exec chmod -R u+rwX {} + 2>/dev/null || true
find "$out" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
out=$(CDPATH= cd -- "$out" && pwd)
fixture=$(mktemp -d /tmp/goonix-col-inuse-XXXXXX)
socket=$fixture/s
daemon_pid= daemon_scope= client_pid= client_scope= watch_pid= watch_scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$watch_pid"; then kill "$watch_pid" 2>/dev/null || true; fi
  if test -n "$client_pid"; then kill "$client_pid" 2>/dev/null || true; fi
  if test -n "$daemon_pid"; then goonix_stop_capped "$daemon_pid" "$daemon_scope" || status=$?; fi
  if test "$status" -ne 0; then cp -a "$fixture" "$out/fixture" || true; fi
  rm -rf "$fixture"
  if test "$status" -eq 0; then
    chmod -R u+rwX "$out" 2>/dev/null || true
    rm -rf "$out"
  fi
  return "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUILE_AUTO_COMPILE=0
export COL_FIXTURE="$fixture" COL_SOCKET="$socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export COL_SEED_N=${COL_SEED_N:-30000}
unset GUIX
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY"
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --listen="$socket" >"$out/daemon.log" 2>&1
daemon_pid=$GOONIX_TEST_PID daemon_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 500); do test -S "$socket" && break; kill -0 "$daemon_pid"; sleep .01; done
test -S "$socket"
kill -0 "$daemon_pid"

goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-seed.scm" >"$out/seed.log" 2>&1

# Watcher first: wait for its "connected" line (connection open, before
# any collection), only then start the collecting client.
goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-watch.scm" >"$out/watch.log" 2>&1
watch_pid=$GOONIX_TEST_PID watch_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do
  grep -q 'WATCH connected' "$out/watch.log" 2>/dev/null && break
  kill -0 "$watch_pid" 2>/dev/null || { echo "WATCH FAIL: watcher died before connecting" >&2; cat "$out/watch.log" >&2; exit 1; }
  sleep .1
done
grep -q 'WATCH connected' "$out/watch.log" || { echo "WATCH FAIL: watcher did not connect within 30s" >&2; cat "$out/watch.log" >&2; exit 1; }

goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-client.scm" >"$out/collector-client.log" 2>&1
client_pid=$GOONIX_TEST_PID client_scope=$GOONIX_TEST_SCOPE

# Wait (bounded) for the watcher to observe the first deletion.  The
# watcher runs under an outer timeout so a blocked connection fails
# here instead of hanging the harness.
watch_deadline=$((SECONDS + 120))
while ! grep -q 'WATCH started' "$out/watch.log" 2>/dev/null; do
  if grep -q 'collector-client:' "$out/collector-client.log" 2>/dev/null; then
    echo "WINDOW FAIL: collection finished before the window opened (increase COL_SEED_N)" >&2
    exit 1
  fi
  kill -0 "$client_pid" 2>/dev/null || { echo "WINDOW FAIL: collecting client died early" >&2; cat "$out/collector-client.log" >&2; exit 1; }
  kill -0 "$watch_pid" 2>/dev/null || {
    # The watcher can print its last line and exit after the loop's grep.
    grep -q 'WATCH started' "$out/watch.log" && break
    echo "WATCH FAIL: watcher exited without started (blocked connection?)" >&2
    cat "$out/watch.log" >&2
    exit 1
  }
  test "$SECONDS" -lt "$watch_deadline" || { echo "WINDOW FAIL: no deletion observed within 120s" >&2; cat "$out/watch.log" >&2; exit 1; }
  sleep .2
done
echo "window open:"
tail -n 2 "$out/watch.log"

# The watcher has seen a deletion, so the client has already flushed its
# PID.  The process started by goonix_start_capped is only its launcher.
collector_pid=$(sed -n 's/^client-pid=//p' "$out/collector-client.log")
if ! [[ $collector_pid =~ ^[1-9][0-9]*$ && $collector_pid != 1 ]]; then
  echo "WINDOW FAIL: missing or invalid collecting client PID" >&2
  exit 1
fi

# Responsiveness on a NEW connection, still inside the window.
if ! timeout 20 "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-resp-client.scm" >"$out/resp.log" 2>&1; then
  echo "RESPONSIVENESS FAIL: new client did not answer within 20s during the collection" >&2
  cat "$out/resp.log" >&2 || true
  exit 1
fi
client_alive=no; kill -0 "$collector_pid" 2>/dev/null && client_alive=yes
result_printed=no; grep -q 'collector-client:' "$out/collector-client.log" 2>/dev/null && result_printed=yes
echo "still-collecting-check: client-alive=$client_alive result-printed=$result_printed"
grep -q 'still-collecting=#t' "$out/resp.log" || {
  echo "RESPONSIVENESS FAIL: answers arrived only after the collection ended" >&2
  cat "$out/resp.log" >&2
  exit 1
}
test "$client_alive" = yes && test "$result_printed" = no || {
  echo "RESPONSIVENESS FAIL: collecting client not still running after the answers" >&2
  exit 1
}

# Disconnect: SIGKILL the collecting client (socket closes abruptly).
kill -9 "$collector_pid" || { echo "DISCONNECT FAIL: could not kill collecting client" >&2; exit 1; }
if test -n "$client_scope"; then systemctl --user stop "$client_scope" 2>/dev/null || true; fi
wait "$client_pid" 2>/dev/null || true
client_pid=

if ! timeout 30 "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-check.scm" >"$out/check.log" 2>&1; then
  echo "DISCONNECT FAIL: bounded collection did not return within 30s after the kill" >&2
  cat "$out/check.log" >&2 || true
  exit 1
fi
grep -q 'collector-disconnect: PASS' "$out/check.log"
cat "$out/resp.log" "$out/check.log"
printf 'collector in-use differential: PASS\n'
cleanup
trap - EXIT
