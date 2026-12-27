#!/usr/bin/env bash
# Regression: what a daemon answers when a build fails.
#
# C++ Worker::exitStatus (nix/libstore/build.cc) gives the status of a failed
# request: 101 when a build timed out, else 100 when one failed for good, else
# 1.  A builder that fails is a failure for good; that of a fixed-output
# derivation, a failure with the disk all but full, and outputs that the
# daemon's checks reject are not.  The Haskell daemon answered 1 for every
# failure of a local builder, and 100 for every failure under --keep-going.
#
# The answer names the goals asked for that failed (C++ buildPaths: "build of
# `a', `b' failed"), and each failed goal's own message and "@ build-failed"
# line go to the client while it is built.  The Haskell daemon answered
# "build of DRV failed: builder failed", naming one dependency or one of the
# failures.
#
# Usage: build-failure.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/build-failure}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$fixture"
fixture=$(CDPATH= cd -- "$fixture" && pwd)
# The "disk" scenario puts the store or build directory on a filesystem with less
# free than the daemons ask of one before they call a failure permanent.
if test "${BUILD_FAILURE_SCENARIO:=main}" = disk && test "$(uname -s)" != GNU; then
  mount -t tmpfs -o size=6m,mode=700 tmpfs "$fixture"
fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture/s"
mkdir -p "$fixture/s/etc" "$fixture/s/cache" "$fixture/s/tmp"
export NIX_STORE_DIR="$fixture/s/store" GUIX_DATABASE_DIRECTORY="$fixture/s/db"
export GUIX_STATE_DIRECTORY="$fixture/s/var" GUIX_DAEMON_SOCKET="$fixture/s/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/s/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/s/etc"
export XDG_CACHE_HOME="$fixture/s/cache" GUILE_AUTO_COMPILE=0
export BUILD_FAILURE_SCENARIO
unset GOONIX_OFFLOAD_PROGRAM
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then tail -50 "$fixture/s/daemon.log" >&2 || true; fi
  if test "$BUILD_FAILURE_SCENARIO" = disk && test "$(uname -s)" = GNU; then
    settrans -fga "$tmp" || status=1
  fi
  exit "$status"
}
# Both daemons check the builder's working directory. On the Hurd a
# private tmpfs can hold the directory even when the user has no pager
# for file data. Keep store inputs and the database outside it.
tmp="$fixture/s/tmp"
trap cleanup EXIT
if test "$BUILD_FAILURE_SCENARIO" = disk && test "$(uname -s)" = GNU; then
  tmp="$GUIX_STATE_DIRECTORY/build"
  mkdir -p "$tmp"
  settrans -ac "$tmp" /hurd/tmpfs 6M </dev/null
fi
# The "sandbox-log" scenario runs the log limit again with sandboxed builders.
chroot_option=--disable-chroot
if test "$BUILD_FAILURE_SCENARIO" = sandbox-log; then chroot_option=; fi
# The daemon runs its build hook as the guix program (C++ settings.guixProgram).
goonix_start_capped "$root/pre-inst-env" env GUIX="$root/daemon/test/differential/build-failure-hook.sh" \
  TMPDIR="$tmp" "$daemon" $chroot_option --no-substitutes --cache-failures \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/s/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/build-failure.scm" | tee "$fixture/s/client.log"
grep -Fq "failed builds, $BUILD_FAILURE_SCENARIO: PASS" "$fixture/s/client.log"
if test "$BUILD_FAILURE_SCENARIO" = main; then
  if test "$(uname -s)" = GNU; then
    echo 'SKIP: sandbox-log (the Hurd daemon always runs builders directly)'
    BUILD_FAILURE_SCENARIO=disk "$0" "$daemon" "$fixture/disk"
  elif unshare --user --map-root-user --mount true 2>/dev/null; then
    BUILD_FAILURE_SCENARIO=disk unshare --user --map-root-user --mount \
      "$0" "$daemon" "$fixture/disk"
    BUILD_FAILURE_SCENARIO=sandbox-log "$0" "$daemon" "$fixture/sandbox"
  else
    echo 'SKIP: the full-disk and sandboxed scenarios (no user namespaces)'
  fi
fi
