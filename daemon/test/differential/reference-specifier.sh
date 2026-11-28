#!/usr/bin/env bash
# Regression: the reference specifiers of allowedReferences,
# allowedRequisites, disallowedReferences and disallowedRequisites are read as
# C++ reads them.
#
# C++ parseReferenceSpecifiers (nix/libstore/build.cc), and its copy in
# checkGoonixReferences (nix/libstore/build-ca.cc), takes a token that is a
# store path by its syntax (isStorePath), whether the path is valid or not,
# then the name of an output of the derivation, and otherwise fails the build
# with "derivation contains an invalid reference specifier `TOKEN'".  The
# Haskell daemon took an output name first and then only a VALID path, and
# failed with "invalid reference specifier" for any other token.  perl-boot0
# (gnu/packages/commencement.scm) has disallowedReferences naming the output
# of %bootstrap-binutils, which a store that builds perl-boot0 need not have:
# in hurdkit-guix CI, `guix system' failed with "build of ...-perl-boot0-...drv
# failed: invalid reference specifier".  The content outputs took any token
# that began with the store directory, a path below a store item too.
#
# The requisites of an output are the closures of its references other than
# the output itself (C++ checkRefs).  The Haskell daemon took the closure of
# the output too, which is not registered yet when the policy is checked.
#
# Usage: reference-specifier.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/reference-specifier}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
# The daemon signs build records of the content- and resolved-addressed
# derivations.
cp "$root/tests/keys/openpgp/signing-key.sec" "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
chmod 0400 "$fixture/etc/signing-key.sec"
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
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/reference-specifier.scm" | tee "$fixture/client.log"
grep -Fq 'reference specifiers as C++ reads them: PASS' "$fixture/client.log"
