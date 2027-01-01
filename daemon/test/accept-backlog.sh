#!/usr/bin/env bash
# Regression: clients which connect while the daemon is busy wait their turn.
# The daemon is stopped, many clients connect without waiting, then it goes on
# and serves every one of them.  The clients are in accept-backlog.scm.
#
# Usage: accept-backlog.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/accept-backlog}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -s "$fixture/daemon.pid"; then
    kill -CONT "$(cat "$fixture/daemon.pid")" 2>/dev/null || true
  fi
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
export ACCEPT_FIXTURE="$fixture"
goonix_start_capped "$root/pre-inst-env" bash -c 'echo $$ >"$0" && exec "$@"' \
  "$fixture/daemon.pid" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"
status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/accept-backlog.scm" >"$fixture/client.log" 2>&1 || status=1
grep -E '^(PASS|FAIL) |^  ' "$fixture/client.log" || { status=1; tail -30 "$fixture/client.log"; }
if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
exit "$status"
