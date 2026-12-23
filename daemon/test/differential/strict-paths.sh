#!/usr/bin/env bash
# Regression: a request refuses a string that is not a store path, as the C++
# daemon does.
#
# Usage: strict-paths.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/strict-paths}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export GUIX="$root/scripts/guix"
export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
# A TCP port makes a client a remote one: take one that nothing answers on.
port=$((20000 + RANDOM % 20000))
while (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; do port=$((port + 1)); done
export STRICT_PATHS_REMOTE="guix://127.0.0.1:$port"
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --listen="$GUIX_DAEMON_SOCKET" --listen="127.0.0.1:$port" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$scope"' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
for i in $(seq 1 300); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep .01; done
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/strict-paths.scm"
