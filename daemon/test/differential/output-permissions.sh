#!/usr/bin/env bash
# Regression: the daemon rejects a build output that its group or others
# can write to, or that is not owned by the build user of its build, as C++
# registerOutputs does ("suspicious ownership or permission on `PATH';
# rejecting this build output"): someone else could have changed it.  See
# output-permissions.scm for the cases:
#   mode   outputs that the builder leaves writable by its group or by
#          others, a file or a directory, are rejected; an ordinary one is
#          the control;
#   owner  two builds at once, without a chroot and with build users: the
#          first writes the output of the second while the second runs; the
#          second's output is not its build user's and is rejected.
#
# Usage: output-permissions.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), without a chroot and
# without build users, the mode case only.  OUTPUT_PERMISSIONS_DAEMON_FLAGS
# replaces --disable-chroot, and OUTPUT_PERMISSIONS_CASES the cases: run as
# root of a user namespace with build users, both cases.
# root-ci-output-permissions.sh runs the mode case as root-ci runs the daemon.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/output-permissions}
client=$root/daemon/test/differential/output-permissions.scm
cases=${OUTPUT_PERMISSIONS_CASES:-mode}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/shared"
chmod 1777 "$fixture/shared"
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
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-900} \
  goonix_start_capped "$root/pre-inst-env" "$daemon" \
    ${OUTPUT_PERMISSIONS_DAEMON_FLAGS:---disable-chroot} --no-substitutes --max-jobs=2 \
    --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${OUTPUT_PERMISSIONS_CASE_TIMEOUT:-300} \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
      t "$name" "$fixture/shared" > "$fixture/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$fixture/case.log" >> "$fixture/client.log"
  grep -E '^  [a-z-]+: |: NO$' "$fixture/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "output permissions: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "output permissions: PASS"
