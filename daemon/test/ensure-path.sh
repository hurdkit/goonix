#!/usr/bin/env bash
# Regression: ensuring a path substitutes it and builds nothing, also for a
# derivation, and operation 82 ensures its derivation before it reads it.  The
# cases are in ensure-path.scm.
#
# Usage: ensure-path.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixtures=${2:-$root/.scratch/ensure-path}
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

status=0
for mode in direct; do
  fixture=$fixtures/$mode
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixtures"
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/signal" "$fixture/substituter-data"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache" ENSURE_SIGNAL="$fixture/signal"
  export GUIX_BINARY_SUBSTITUTE_URL="file://$fixture/substituter-data"
  export GUIX_ALLOW_UNAUTHENTICATED_SUBSTITUTES=yes
  sandbox=--disable-chroot
  goonix_start_capped "$root/pre-inst-env" "$daemon" --no-offload "$sandbox" \
    --substitute-urls="$GUIX_BINARY_SUBSTITUTE_URL" --listen="$GUIX_DAEMON_SOCKET" \
    >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/ensure-path.scm" >"$fixture/client.log" 2>&1 || status=1
  grep -E '^(PASS|FAIL) ' "$fixture/client.log" | sed "s/\$/ ($mode)/" ||
    { status=1; tail -30 "$fixture/client.log"; }
  if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
  goonix_stop_capped "$pid" "$scope"
  pid=
done
exit "$status"
