#!/usr/bin/env bash
# Regression: a build of a content-addressed derivation, of either
# addressing, leaves an output that is valid already alone, as C++ does.
#
# C++ goonixPrepareLocalBuild (nix/libstore/build-goonix.inc) builds a
# content-addressed derivation locally with a token for each floating output
# that is not valid, and keeps the path of a valid selected one; a
# resolved-addressed derivation builds at its own paths.  tryToBuild,
# finaliseGoonixOutputs and registerOutputs then work on the missing paths
# only, as for any derivation.  The Haskell daemon took no valid outputs into
# account for these derivations: it tokenised every floating output of both
# addressings, so that a rebuild of a resolved-addressed derivation with a
# collected output failed ("path `...' is not a valid store path") and one of
# a content-addressed derivation built its valid output anew under another
# path; and a build of a resolved derivation by its own file name deleted its
# valid output and built it again at the same path.  As root, the builder
# of each case must also be a build user, which C++ makes every builder: the
# Haskell daemon started a content-addressed build from the first step of
# its goal without one, in a sandbox whose user was root.
#
# The cases are in keep-valid-ca.scm: a derivation with the outputs out and
# lib, built, out collected, then built again (collected), built again with a
# builder that fails (failed), or its resolved derivation built (direct).
#
# Usage: keep-valid-ca.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), without a chroot,
# where the cases hold for the Haskell daemon only: the C++ daemon gives the
# builder the real path of the valid output (keep-valid-outputs.sh says why),
# which the builder cannot write.  KEEP_VALID_CA_DAEMON_FLAGS replaces
# --disable-chroot, for a run with a chroot as root of a user namespace with
# build users.  The comparison with C++ is root-ci-keep-valid-ca.sh, with the
# chroot as root-ci runs the daemon; both daemons must pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/keep-valid-ca}
client=$root/daemon/test/differential/keep-valid-ca.scm
cases=${KEEP_VALID_CA_CASES:-resolved-collected resolved-failed resolved-direct content-collected content-failed content-direct}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/gate"
# The daemon signs the build records of content-addressed derivations.
cp "$root/tests/keys/openpgp/signing-key.sec" "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
chmod 0400 "$fixture/etc/signing-key.sec"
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
  goonix_start_capped "$root/pre-inst-env" "$daemon" ${KEEP_VALID_CA_DAEMON_FLAGS:---disable-chroot} --no-substitutes \
    --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${KEEP_VALID_CA_CASE_TIMEOUT:-180} \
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
  echo "valid outputs of CA derivations are kept: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "valid outputs of CA derivations are kept: PASS"
