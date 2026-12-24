#!/usr/bin/env bash
# Each line the daemon says on standard error arrives in one write; see
# log-lines.scm.
#
# Usage: log-lines.sh [DAEMON]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=$(mktemp -d /tmp/goonix-log-lines-XXXXXX)
cleanup() {
  status=$?
  trap - EXIT
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture" 2>/dev/null || true
  return "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/s"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUILE_AUTO_COMPILE=0
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY"

# The lines which the cases below do not bring about go through logLine too:
# nothing writes to standard error past it.
failed=0
direct=$(grep -rnE 'hPut[A-Za-z]* +stderr|hPrint +stderr' \
           "$root/daemon/src" "$root/daemon/app" |
           grep -v '/Goonix/Failure\.hs:' || true
         grep -rnE 'fprintf *\( *stderr|perror *\(' "$root/daemon/cbits" || true)
if test -z "$direct"; then
  echo "PASS nothing writes to standard error but in one piece"
else
  echo "FAIL nothing writes to standard error but in one piece:"
  echo "$direct"
  failed=1
fi

goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/log-lines.scm" "$root/pre-inst-env" "$daemon" || failed=1
exit "$failed"
