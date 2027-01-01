#!/usr/bin/env bash
# Regression: a flat fixed output is a regular file without execute
# permission.  Run real builds in a fresh private store; GOONIX_HS_DAEMON
# names another daemon to run them under (the C++ one gives the reference
# behaviour).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/fixed-output-plain}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-180}
export GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GOONIX_PLAIN_FIXTURE="$fixture"
# The builders run without a chroot and use the programs of the machine.
GOONIX_PLAIN_BIN=$(dirname "$(command -v mkfifo)")
export GOONIX_PLAIN_BIN
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT
goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --disable-chroot --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
  > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/fixed-output-plain.scm" > "$fixture/client.log" 2>&1 || status=$?
cat "$fixture/client.log"
test "$status" -eq 0
grep -F 'flat fixed outputs are plain files: PASS' "$fixture/client.log"
