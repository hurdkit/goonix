#!/usr/bin/env bash
# An import which stops halfway leaves nothing in the store and no descriptor
# open in the daemon: an archive which breaks off or turns bad deep inside a
# directory, and a client which goes away in the middle of a large file.  The
# client is import-interrupted.scm.
#
# Usage: import-interrupted.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/import-interrupted}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

goonix_start_capped "$root/pre-inst-env" bash -c 'echo $$ >"$0" && exec "$@"' \
  "$fixture/daemon.pid" "$daemon" --disable-chroot --no-substitutes --no-offload \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
IMPORT_DAEMON_PID=$(cat "$fixture/daemon.pid") goonix_run_capped "$root/pre-inst-env" \
  guile --no-auto-compile "$root/daemon/test/import-interrupted.scm" || status=1
test "$status" = 0 || tail -n 10 "$fixture/daemon.log" >&2
exit "$status"
