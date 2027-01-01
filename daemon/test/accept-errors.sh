#!/usr/bin/env bash
# Regression: a daemon which runs short of descriptors serves on.  Of more
# clients than its limit leaves room for, the others wait, a build runs to its
# end meanwhile, and each is served as those before it leave.  A client it
# cannot take waits and is served later, one whose session cannot open its
# files is told so, and what a failed request has opened is closed again.  The
# clients are in accept-errors.scm.
#
# Usage: accept-errors.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree) with a low limit of open files.
# The cases which change that limit while it runs need prlimit and /proc.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/accept-errors}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  touch "$fixture/signal/go" 2>/dev/null || true
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$(dirname "$fixture")"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/signal"
mkfifo "$fixture/signal/tick"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
export ACCEPT_FIXTURE="$fixture" ACCEPT_LIMIT=64
# Each capability of the runtime holds descriptors of its own: a fixed number
# of them, so that the limit leaves the same room on every machine.
# Both the limit and the hard one, or the daemon would raise it.
GHCRTS=-N2 goonix_start_capped "$root/pre-inst-env" bash -c \
  'ulimit -n "$0" && echo $$ >"$1" && shift && exec "$@"' \
  "$ACCEPT_LIMIT" "$fixture/daemon.pid" "$daemon" --disable-chroot \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"
status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/accept-errors.scm" >"$fixture/client.log" 2>&1 || status=1
grep -E '^(PASS|FAIL|SKIP) |^  ' "$fixture/client.log" || { status=1; tail -30 "$fixture/client.log"; }
if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
# What the daemon says: once for each time it could take no client, not once
# for each try, and nothing when none waits.
said=$(grep -c 'cannot accept a client' "$fixture/daemon.log" || true)
expected=1
if grep -q '^SKIP ' "$fixture/client.log"; then expected=0; fi
if test "$said" -eq "$expected"; then
  echo "PASS the failure to accept is said $expected time(s)"
else
  echo "FAIL the failure to accept is said $said time(s), not $expected"; status=1
fi
# That clients have to wait is said, and not again for each of them.
full=$(grep -c 'the next ones wait' "$fixture/daemon.log" || true)
if test "$full" -ge 1 && test "$full" -le 4; then
  echo "PASS the daemon says that clients wait"
else
  echo "FAIL the daemon says $full times that clients wait"; status=1
fi
if test "$status" -ne 0; then tail -20 "$fixture/daemon.log" >&2; fi
exit "$status"
