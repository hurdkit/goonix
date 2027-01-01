#!/usr/bin/env bash
# Regression: on the Hurd, a builder's malloc runs without fastbins, which are
# not safe there with several processors; elsewhere the daemon adds nothing.
# A derivation's own GLIBC_TUNABLES stands everywhere.
#
# Usage: builder-malloc.sh [DAEMON]
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
. "$root/daemon/test/lib.sh"
export GUILE_AUTO_COMPILE=0
fixture=$(mktemp -d /tmp/goonix-builder-malloc.XXXXXX)
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then
    tail -20 "$fixture/daemon.log" >&2 || true
  else
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  fi
  return "$status"
}
trap cleanup EXIT

"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture/s"
mkdir -p "$fixture/s/etc" "$fixture/s/cache"
export NIX_STORE_DIR="$fixture/s/store" GUIX_DATABASE_DIRECTORY="$fixture/s/db"
export GUIX_STATE_DIRECTORY="$fixture/s/var" GUIX_DAEMON_SOCKET="$fixture/s/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/s/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/s/etc"
export XDG_CACHE_HOME="$fixture/s/cache"
# What this daemon has in its own environment does not reach a builder.
export GLIBC_TUNABLES=glibc.malloc.arena_max=1
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
unset GLIBC_TUNABLES
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

GOONIX_TEST_TIMEOUT=300 goonix_run_capped "$root/pre-inst-env" \
  guile --no-auto-compile "$here/builder-malloc.scm"
