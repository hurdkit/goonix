#!/usr/bin/env bash
# Regression: the unprivileged sandbox must apply its synthetic uid and gid.
# Run a real builder in a fresh private store, with no build-user pool and
# the chroot sandbox enabled.  It must not pass by omitting a second group.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
if goonix_no_sandbox; then
  echo 'SKIP: synthetic groups require a user namespace'
  exit 77
fi
fixture=${1:-$root/.scratch/sandbox-synthetic-gid}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-180}
export GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT
# No --disable-chroot and no --build-users-group: this is the affected mode.
goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
  > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/seed-restore.scm" > "$fixture/seed.log" 2>&1
status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/sandbox-synthetic-gid.scm" > "$fixture/client.log" 2>&1 || status=$?
cat "$fixture/client.log"
test "$status" -eq 0
grep -F 'synthetic uid/gid and every reported group accepts chgrp: PASS' "$fixture/client.log"
