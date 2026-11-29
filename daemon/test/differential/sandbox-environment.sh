#!/usr/bin/env bash
# Regression: the build chroot gives a builder what the C++ daemon gives it.
#
# C++ DerivationGoal::startBuilder (nix/libstore/build.cc) sets up a nearly
# empty /dev in the chroot: the devices full, kvm, null, random, tty, urandom
# and zero, the directories pts and shm, and the links fd -> /proc/self/fd and
# stdin, stdout, stderr -> /proc/self/fd/0, 1, 2; the spawn phases of
# nix/libutil/spawn.cc mount /proc, a tmpfs on /dev/shm and a devpts on
# /dev/pts.  The Haskell daemon made neither the links nor /dev/shm: a builder
# that runs `cc -E /dev/stdin' failed ("cc1: fatal error: /dev/stdin: No such
# file or directory", hurd-9pfs through mig), and so did anything that writes
# to /dev/stderr or keeps POSIX shared memory in /dev/shm.
#
# The cases are in sandbox-environment.scm: it builds a derivation whose
# builder, sandbox-environment-builder.scm, records what it sees in its
# chroot (the entries of /, /dev, /etc, /tmp and the store, the mounts, the
# files of /etc, its identity, namespaces, personality, umask, capabilities,
# signals, limits, descriptors, environment, host and domain name) and
# checks what builders do with /dev: read /dev/stdin when stdin is a pipe,
# write to /dev/stdout and /dev/stderr, open /dev/fd/N, create a file in
# /dev/shm, open /dev/ptmx.  This script builds it with each daemon,
# unprivileged with the chroot (the daemon makes a user namespace for each
# build), on a fresh store of the same name, and compares the two records.
# Both daemons start under the umask 0002 with the default action for every
# signal: the C++ daemon sets its own umask, and what a builder gets must not
# depend on the umask a daemon was started with.
#
# Usage: sandbox-environment.sh [CXX-DAEMON] [HS-DAEMON] [SCRATCH]
# Passes when the second daemon passes every check and its record is the C++
# daemon's.  SANDBOX_ENVIRONMENT_SEED names saved downloads for the
# bootstrap Guile (default ~/.cache/goonix-test-seed, when it exists).
# root-ci-sandbox-environment.sh records the same as root-ci runs the
# daemon: namespace root, build users.
set -uo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
cxx=${1:-${GOONIX_CXX_DAEMON:-$root/.scratch/hs0-cxx-daemon}}
hs=${2:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}
scratch=${3:-$root/.scratch/sandbox-environment}
seed=${SANDBOX_ENVIRONMENT_SEED:-$HOME/.cache/goonix-test-seed}
client=$root/daemon/test/differential/sandbox-environment.scm
test -x "$cxx" || { echo "NO_CXX_DAEMON $cxx"; exit 2; }
test -x "$hs" || { echo "NO_HS_DAEMON $hs"; exit 2; }
test -d "$seed" || seed=
mkdir -p "$scratch" || exit 2

run_lane() { # LABEL DAEMON
  local label=$1 daemon=$2 fixture=$scratch/run status=0
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture" || return 2
  mkdir -p "$fixture/etc" "$fixture/cache"
  (
    export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
    export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
    export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
    export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
    umask 0002
    GOONIX_TEST_TIMEOUT=${SANDBOX_ENVIRONMENT_TIMEOUT:-900} \
      goonix_start_capped env --default-signal "$root/pre-inst-env" "$daemon" \
        --no-substitutes --listen="$GUIX_DAEMON_SOCKET" > "$scratch/$label.daemon.log" 2>&1
    pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
    trap 'goonix_stop_capped "$pid" "$scope"' EXIT
    for i in $(seq 1 300); do
      test -S "$GUIX_DAEMON_SOCKET" && break
      kill -0 "$pid" 2>/dev/null || break
      sleep .01
    done
    test -S "$GUIX_DAEMON_SOCKET" || { echo "$label: the daemon did not start"; exit 2; }
    GOONIX_TEST_TIMEOUT=${SANDBOX_ENVIRONMENT_TIMEOUT:-900} \
      goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
        "$scratch/$label.record" $seed > "$scratch/$label.client.log" 2>&1
  ) || status=$?
  sed "s|^|  $label: |" "$scratch/$label.client.log" | grep -E ': (pass|FAIL)|sandbox-environment:' || true
  return "$status"
}

rm -f "$scratch"/cxx.record* "$scratch"/hs.record*
run_lane cxx "$cxx"; cxx_status=$?
run_lane hs "$hs"; hs_status=$?
if test "$cxx_status" -ne 0; then
  echo "sandbox environment: the C++ daemon fails its own checks (status $cxx_status); see $scratch/cxx.client.log"
  exit 2
fi
if ! test -s "$scratch/hs.record"; then
  echo "sandbox environment: FAIL (no record; see $scratch/hs.client.log)"
  exit 1
fi
diff -u "$scratch/cxx.record" "$scratch/hs.record" > "$scratch/cxx-vs-hs.diff"
same=$?
if test "$same" -ne 0; then
  echo "differences from the C++ daemon's record ($scratch/cxx-vs-hs.diff):"
  grep -E '^[-+][^-+]' "$scratch/cxx-vs-hs.diff" | sed 's/^/  /'
fi
if test "$hs_status" -eq 0 && test "$same" -eq 0; then
  echo "sandbox environment: PASS"
else
  echo "sandbox environment: FAIL"
  exit 1
fi
