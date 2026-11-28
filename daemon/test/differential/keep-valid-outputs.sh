#!/usr/bin/env bash
# Regression: a build of a derivation leaves its outputs that are valid
# already alone, and builds the others.
#
# C++ DerivationGoal::tryToBuild (nix/libstore/build.cc) takes the output
# locks, finds the valid outputs and deletes only the outputs that exist and
# are not valid.  startBuilder builds the others: in a chroot the builder
# writes every output inside it and only the missing ones are moved to the
# store; without one the valid outputs are redirected by hash rewriting
# (addHashRewrite), so the builder writes them elsewhere, and the missing
# ones are rewritten back.  registerOutputs registers only the missing
# outputs.  The Haskell daemon deleted every output before a normal build,
# valid ones included, copied every output out of its sandbox and registered
# them all again: a derivation with a valid output and another to build lost
# the valid one for the length of the build, and for good when the build
# failed or was cancelled, while the database still said it was valid (seen
# on a host: a gcc lib output, valid and substituted, gone from the store
# after a build of gcc was cancelled; builds that mounted it failed).
#
# The cases are in keep-valid-outputs.scm; each builds a derivation with the
# outputs out and lib, lib valid and out not, or both valid for check and
# repair.  Each case runs in a client of its own, with a time limit.
#
# Usage: keep-valid-outputs.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), without a chroot.
# There the cases hold for the Haskell daemon only, which redirects the valid
# outputs as described above: the builder sees the redirected path in $lib
# (in $out and $lib for a check), writes it, and the valid outputs are
# neither written nor deleted; a repair deletes the outputs and builds them
# in place, as before.  The C++ daemon records the
# redirections (addHashRewrite fills rewritesToTmp) but never rewrites the
# builder's environment or arguments with them, so its builder gets the real
# path of the valid output, cannot write that read-only file, and the build
# fails: run against C++, every case but b fails ("Permission denied"), with
# the valid outputs intact.  The comparison with the C++ daemon is
# root-ci-keep-valid-outputs.sh, which runs the same cases with the chroot,
# as root-ci runs the daemon; both daemons must pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/keep-valid-outputs}
client=$root/daemon/test/differential/keep-valid-outputs.scm
cases=${KEEP_VALID_OUTPUTS_CASES:-a b c d e-check e-check-differs e-repair}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/gate"
mkfifo "$fixture/gate/tick"
chmod 0777 "$fixture/gate"
chmod 0666 "$fixture/gate/tick"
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
# The daemon outlives every case; a case has its own limit.
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-1800} \
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${KEEP_VALID_OUTPUTS_CASE_TIMEOUT:-180} \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
      "$fixture/gate" "$name" > "$fixture/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$fixture/case.log" >> "$fixture/client.log"
  grep -E '^  .*: NO$' "$fixture/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "valid outputs are kept: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "valid outputs are kept: PASS"
