#!/usr/bin/env bash
# Regression: a collection keeps the items that running processes use, which
# the daemon learns from 'guix gc --list-busy', and does not run when that
# program fails.
#
# Usage: collector-busy.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/collector-busy}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export GUIX="$root/scripts/guix" GUILE_AUTO_COMPILE=0
export BUSY_WORK="$fixture/work"
mkdir -p "$BUSY_WORK/tree"
echo contents >"$BUSY_WORK/tree/file"
# Stands in for the daemon's guix program: it names the items in use that the
# test wrote, and ends with the status the test wrote.
helper=$fixture/guix
cat >"$helper" <<HELPER
#!/usr/bin/env bash
test "\${1:-} \${2:-}" = "gc --list-busy" || exit 1
cat "$fixture/work/busy" 2>/dev/null
exit "\$(cat "$fixture/work/status" 2>/dev/null || echo 0)"
HELPER
chmod +x "$helper"
# pre-inst-env sets GUIX to the real program: name the stand-in after it.
goonix_start_capped "$root/pre-inst-env" env GUIX="$helper" "$daemon" --disable-chroot \
  --no-substitutes --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$scope"' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/collector-busy.scm"
