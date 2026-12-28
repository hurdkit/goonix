#!/usr/bin/env bash
# Regression: a builder that is outside the store is refused.
#
# C++ execBuilderOrBuiltin (nix/libstore/build.cc) canonicalises the builder's
# name, inside the chroot when there is one, requires the result to be in the
# store and executes that.
#
# Usage: builder-location.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), with and without the
# sandbox; both daemons must pass it.  BUILDER_LOCATION_PROC_LINKS=0 for one
# that cannot read a link of /proc, as C++: its readLink (nix/libutil/util.cc)
# gives readlink a buffer of the link's st_size, which is 0 there, so it refuses
# the builder that is a link to /proc/self/exe with what readlink answered.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/builder-location}
export BUILDER_LOCATION_PROC_LINKS=${BUILDER_LOCATION_PROC_LINKS:-1}
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then tail -30 "$fixture/daemon.log" >&2 || true; fi
  return "$status"
}
trap cleanup EXIT

failed=0
for mode in direct sandbox; do
  if [[ $mode == sandbox ]] && goonix_no_sandbox; then
    echo "SKIP: sandbox builder locations require chroot"
    continue
  fi
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
  chroot_option=
  if test "$mode" = direct; then chroot_option=--disable-chroot; fi
  goonix_start_capped "$root/pre-inst-env" "$daemon" --no-substitutes --no-offload \
    --listen="$GUIX_DAEMON_SOCKET" $chroot_option >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/differential/builder-location.scm" "$mode" >"$fixture/client.log" 2>&1 || true
  cat "$fixture/client.log"
  grep -Fq "builder location, $mode: PASS" "$fixture/client.log" || failed=1
  goonix_stop_capped "$pid" "$scope"
  pid=
done
test "$failed" = 0
echo 'builder location: PASS'
