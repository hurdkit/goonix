#!/usr/bin/env bash
# Regression: a builder that could not be set up or executed says why.
#
# C++ runChildSetup (nix/libutil/spawn.cc) writes "while setting up the child
# process: in phase PHASE: REASON".  When the exec phase fails, the line is in
# the build log and the build fails like any builder that ends with status 1.
# When an earlier phase fails, the line is the whole answer, with status 1,
# and no build has started (nix/libstore/build.cc, startBuilder).  The Haskell
# daemon ran a builder that was missing without a sandbox into an empty log,
# called the line "guix-sandbox: child setup" with one, and answered "builder
# failed" for both kinds.
#
# Usage: child-setup.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), with and without the
# sandbox; both daemons must pass it.  CHILD_SETUP_LOGGED=0 for one that keeps
# the line of an earlier phase out of the build log, as C++ does.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/child-setup}
export CHILD_SETUP_LOGGED=${CHILD_SETUP_LOGGED:-1}
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then tail -30 "$fixture/daemon.log" >&2 || true; fi
  return "$status"
}
trap cleanup EXIT

# run_case CASE DAEMON-OPTION...
run_case() {
  local case=$1
  shift
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
  goonix_start_capped "$root/pre-inst-env" "$daemon" --no-substitutes --no-offload \
    --listen="$GUIX_DAEMON_SOCKET" "$@" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/differential/child-setup.scm" "$case" >"$fixture/client.log" 2>&1 ||
    { cat "$fixture/client.log"; exit 1; }
  cat "$fixture/client.log"
  grep -Fq "child setup, $case: PASS" "$fixture/client.log"
  goonix_stop_capped "$pid" "$scope"
  pid=
}

# The build log of the derivation NAME, unpacked.
build_log() {
  local log
  log=$(find "$fixture/var/log/guix" -type f -name "*-$1.drv*" -print -quit)
  test -n "$log" || { echo "no build log of $1" >&2; return 1; }
  case $log in
    *.gz) gzip -cd "$log" ;;
    *.bz2) bzip2 -cd "$log" ;;
    *) cat "$log" ;;
  esac
}

# CHILD_SETUP_MODES picks some of the three cases.
for mode in ${CHILD_SETUP_MODES:-direct sandbox early}; do
  if [[ $mode != direct ]] && goonix_no_sandbox; then
    echo "SKIP: $mode child setup requires chroot"
    continue
  fi
  case $mode in
    direct) run_case direct --disable-chroot ;;
    sandbox) run_case sandbox ;;
    early)
      run_case early --chroot-directory=/goonix-missing=/goonix-no-such-source
      test "$CHILD_SETUP_LOGGED" = 1 || continue
      build_log early-failure >"$fixture/build.log"
      cat "$fixture/build.log"
      grep -F "while setting up the child process: in phase " "$fixture/build.log"
      echo 'child setup, early, build log: PASS'
      continue ;;
  esac
  build_log "missing-builder-$mode" >"$fixture/build.log"
  cat "$fixture/build.log"
  grep -F "while setting up the child process: in phase exec: getting status of \`" "$fixture/build.log"
  grep -F "/no-such-builder': No such file or directory" "$fixture/build.log"
  echo "child setup, $mode, build log: PASS"
done
echo 'child setup: PASS'
