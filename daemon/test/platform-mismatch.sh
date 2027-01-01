#!/usr/bin/env bash
# Regression: the local build platform contract.
# A derivation whose system names another operating system than the daemon's
# own is not built locally: the exec phase reports the C++ platform error and
# the build fails, status 100 (a fixed-output one with 1), and the output
# never becomes valid.  A derivation for the daemon's own system builds
# (successful control), and a mismatched derivation that does not prefer a
# local build is offered to the offload hook first; the hook declines, so the
# local build runs and is rejected as above (C++ tryBuildHook before
# startBuilder).  Runs real builds in a fresh private store.
# GOONIX_HS_DAEMON names another daemon to run them under (the C++ one is the
# reference behaviour).
#
# Usage: platform-mismatch.sh [FIXTURE]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/platform-mismatch}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
# Three scenarios, each a Guile start that loads the Guix modules
# (GUILE_AUTO_COMPILE=0 makes that a few minutes); the daemon must outlive
# all of them, so the cap is the whole test, not one scenario.
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-900}
export GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/substituter-data"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
export GUIX_BINARY_SUBSTITUTE_URL="file://$fixture/substituter-data"
export GUIX_ALLOW_UNAUTHENTICATED_SUBSTITUTES=yes
# The daemon runs its offload hook and its guix helper as the guix program
# (GUIX, C++ settings.guixProgram): this hook records an offload offer and
# declines, so the daemon builds locally, and passes every other invocation
# (substitute --query) to the tree's own client.
export PLATFORM_MISMATCH_HOOK_LOG="$fixture/hook.log"
export PLATFORM_MISMATCH_GUIX="$root/scripts/guix"
scenarios="local offload"
if test -x "$PLATFORM_MISMATCH_GUIX"; then
  scenarios="$scenarios substitute"
else
  echo 'SKIP: substitute scenario (scripts/guix not built)'
fi
hook="$root/daemon/test/platform-mismatch-hook.sh"
test -x "$hook" || { echo "FAIL: the offload hook is not executable: $hook" >&2; exit 1; }
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT
goonix_start_capped "$root/pre-inst-env" env GUIX="$hook" "$daemon" \
  --disable-chroot --substitute-urls="$GUIX_BINARY_SUBSTITUTE_URL" \
  --listen="$GUIX_DAEMON_SOCKET" \
  > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
for scenario in $scenarios; do
  export PLATFORM_MISMATCH_SCENARIO=$scenario
  status=0
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/platform-mismatch.scm" > "$fixture/$scenario.log" 2>&1 || status=$?
  cat "$fixture/$scenario.log"
  test "$status" -eq 0
done
grep -F 'platform mismatch scenario local: PASS' "$fixture/local.log"
grep -F 'offload is offered a mismatched derivation before the local build: PASS' "$fixture/offload.log"
if test -f "$fixture/substitute.log"; then
  grep -F 'mismatched derivation with a valid substitute: PASS' "$fixture/substitute.log"
fi
