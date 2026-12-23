#!/usr/bin/env bash
# Regression: a request refuses a string that is not a store path, as the C++
# daemon does, and what a substituter reports is held to the same rules.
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
# The substituter answers each query with what the test wrote for it.  The
# same program is asked which items are in use before a collection: none.
mkdir -p "$fixture/replies"
helper=$fixture/substituter
cat >"$helper" <<HELPER
#!/usr/bin/env bash
test "\${1:-} \${2:-}" = "gc --list-busy" && exit 0
test "\${1:-} \${2:-}" = "substitute --query" || exit 1
# Until the test writes an answer, nothing is substitutable.
while read -r command _; do
  cat "$fixture/replies/\$command" >&4 2>/dev/null || echo >&4
done
HELPER
chmod +x "$helper"
export STRICT_PATHS_REPLIES="$fixture/replies"
# pre-inst-env sets GUIX to the real program: name the substituter after it.
# Substitutes stay on in the daemon, so that a client can ask for them.
goonix_start_capped "$root/pre-inst-env" env GUIX="$helper" "$daemon" --disable-chroot \
  --listen="$GUIX_DAEMON_SOCKET" --listen="127.0.0.1:$port" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$scope"' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
for i in $(seq 1 300); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep .01; done
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/strict-paths.scm"
