#!/usr/bin/env bash
# Regression: the links directory is made when the store is opened, and it is a
# directory.  Open a fresh private store in three states; GOONIX_HS_DAEMON
# names another daemon to run them under (the C++ one gives the reference
# behaviour).  GOONIX_LINKS_LINK_CASE=0 leaves out the link, which the C++
# daemon takes for the directory it leads to.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
base=${1:-$root/.scratch/links-directory}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-180}
export GUILE_AUTO_COMPILE=0
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

# Open the store of a new fixture, whose links directory SETUP has prepared,
# and check what a client finds: `served' or `refused'.
check() {
  local name=$1 expected=$2 setup=$3 fixture=$base/$1
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/elsewhere"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  eval "$setup"
  goonix_start_capped "$root/pre-inst-env" "$daemon" \
    --disable-chroot --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
    > "$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  # A daemon which refuses to start leaves no socket.
  for i in $(seq 1 6000); do
    test -S "$GUIX_DAEMON_SOCKET" && break
    jobs -pr | grep -qx "$pid" || break
    sleep .01
  done
  local status=0
  GOONIX_LINKS_EXPECTED=$expected goonix_run_capped "$root/pre-inst-env" \
    guile --no-auto-compile "$root/daemon/test/links-directory.scm" \
    > "$fixture/client.log" 2>&1 || status=$?
  goonix_stop_capped "$pid" "$scope"
  pid= scope=
  if test "$status" -eq 0; then
    echo "PASS $name: $expected"
  else
    echo "FAIL $name: expected $expected"
    cat "$fixture/client.log" "$fixture/daemon.log"
    failures=$((failures + 1))
  fi
}

failures=0
mkdir -p "$base"
check absent served ':'
check file refused ': > "$fixture/store/.links"'
if test "${GOONIX_LINKS_LINK_CASE:-1}" = 1; then
  check link refused 'ln -s "$fixture/elsewhere" "$fixture/store/.links"'
fi
test "$failures" -eq 0
echo 'links directory: PASS'
