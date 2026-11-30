#!/usr/bin/env bash
# Regression: a check build (--check) of a derivation whose outputs name one
# another finds a deterministic build deterministic.  The check builds the
# outputs at other paths, so each output names its siblings at their check
# paths; those must be the original paths again before the outputs are
# compared, as C++ registerOutputs rewrites them back (rewritesFromTmp holds
# every output's).  See check-siblings.scm for the cases:
#   siblings  out names lib and itself, doc names out, the same bytes every
#             time: the check succeeds and the outputs stay as they were;
#   control   out differs every time: the check fails.
#
# Usage: check-siblings.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), without a chroot.
# CHECK_SIBLINGS_DAEMON_FLAGS replaces --disable-chroot, for a run as root
# of a user namespace with build users and chroot builds.  C++ checks
# nothing without a chroot: it never gives the builder the redirected paths
# (rewritesToTmp is not applied), so the builder of the check writes to the
# valid outputs and is refused (Permission denied).  Run it with a chroot.
# root-ci-check-siblings.sh runs the cases as root-ci runs the daemon.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/check-siblings}
client=${CHECK_SIBLINGS_CLIENT:-$root/daemon/test/differential/check-siblings.scm}
cases=${CHECK_SIBLINGS_CASES:-siblings control}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600} \
  goonix_start_capped "$root/pre-inst-env" "$daemon" \
    ${CHECK_SIBLINGS_DAEMON_FLAGS:---disable-chroot} --no-substitutes \
    --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${CHECK_SIBLINGS_CASE_TIMEOUT:-300} \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
      t "$name" > "$fixture/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$fixture/case.log" >> "$fixture/client.log"
  grep -E '^  (normal|check) build: |: NO$' "$fixture/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "check of sibling outputs: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "check of sibling outputs: PASS"
