#!/usr/bin/env bash
# Regression: the walk from a path to the roots ends when the paths form a
# cycle.  With gc-keep-outputs and gc-keep-derivations both on, a derivation
# and its output keep each other; a database can also hold paths that name one
# another, which neither daemon registers.
#
# Usage: collector-cycle.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.  The collection of two paths that name one another is asked of the
# Haskell daemon alone: C++ deletePathRecursive follows them without end.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/collector-cycle}
if grep -qa GoonixziStore "$daemon"; then export CYCLE_COLLECT=1; fi
export GUIX="$root/scripts/guix" GUILE_AUTO_COMPILE=0
# A walk that does not end grows until it meets its memory or time limit.
export GOONIX_TEST_TIMEOUT=120
pid= scope=
trap 'test -z "$pid" || goonix_stop_capped "$pid" "$scope"' EXIT
failed=0
run_case() { # case daemon-options...
  local dir=$fixture/$1
  export CYCLE_CASE=$1; shift
  if test -e "$dir"; then chmod -R u+rwX "$dir" 2>/dev/null || true; rm -rf "$dir"; fi
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$dir"
  export NIX_STORE_DIR="$dir/store" GUIX_DATABASE_DIRECTORY="$dir/db"
  export GUIX_STATE_DIRECTORY="$dir/var" GUIX_DAEMON_SOCKET="$dir/var/socket"
  export GUIX_LOG_DIRECTORY="$dir/var/log/guix" CYCLE_WORK="$dir/work"
  mkdir -p "$CYCLE_WORK"
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --no-offload "$@" --listen="$GUIX_DAEMON_SOCKET" >"$dir/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/differential/collector-cycle.scm" || failed=1
  goonix_stop_capped "$pid" "$scope"
  pid=
}
run_case keep --gc-keep-outputs=yes --gc-keep-derivations=yes
run_case refs
test "$failed" = 0 && echo "collector-cycle: PASS"
