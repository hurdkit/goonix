#!/usr/bin/env bash
# Regression: a root that cannot be read takes no other root with it, a link
# to a file inside an item keeps the item, and a collection does not run when
# a root cannot be read for a reason that may pass.
#
# Usage: collector-roots.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/collector-roots}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export GUIX="$root/scripts/guix" GUILE_AUTO_COMPILE=0
export ROOTS_WORK="$fixture/work"
mkdir -p "$ROOTS_WORK/tree"
echo contents >"$ROOTS_WORK/tree/file"
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$scope"; chmod u+rwx "$fixture/var/gcroots/closed" 2>/dev/null || true' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/collector-roots.scm"
