#!/usr/bin/env bash
# Build slots are held only while a builder or substituter runs.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
out=${1:-$root/.scratch/hs-build-slots}
mkdir -p "$out"
fixture=$(mktemp -d /tmp/goonix-build-slots-XXXXXX)
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  rm -f "$fixture/hold-lock"
  for name in x y z v w u; do test -e "$fixture/release-$name" || touch "$fixture/release-$name"; done
  exec 9>&- 2>/dev/null || true
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then cp -a "$fixture" "$out/fixture"; fi
  # Registered store paths are read-only and build-user owned, so a
  # plain rm -rf fails here; under set -e inside this trap that
  # failure used to replace the scenario's real exit status with 1.
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture" 2>/dev/null || true
  exit "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/s"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export HS_BUILD_SLOTS_FIXTURE="$fixture" GUILE_AUTO_COMPILE=0
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY"
mkfifo "$fixture/tick"
exec 9<>"$fixture/tick"
options=(--max-jobs=1)
case ${HS_BUILD_SLOTS_SCENARIO:-} in
  zero-limit) options=(--max-jobs=0) ;;
  default-jobs|mixed-jobs) options=(+RTS -N2 -RTS) ;;
esac
# The scenarios which fetch a substitute have one in a directory.
substitutes=--no-substitutes
case ${HS_BUILD_SLOTS_SCENARIO:-} in
  queued-substitute|download-free|queue-own-download)
    export GUIX_BINARY_SUBSTITUTE_URL="file://$fixture/substituter-data"
    export GUIX_ALLOW_UNAUTHENTICATED_SUBSTITUTES=yes XDG_CACHE_HOME="$fixture/cache"
    mkdir -p "$fixture/substituter-data" "$fixture/cache"
    substitutes=--substitute-urls=$GUIX_BINARY_SUBSTITUTE_URL ;;
esac
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot "$substitutes" "${options[@]}" --listen="$GUIX_DAEMON_SOCKET" >"$out/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
# Seed the fresh store with the cached downloads (incl. the bootstrap
# bash): the checkout carries no bootstrap binaries and this test is
# offline.  Same step as engine-scheduler.sh.
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/seed-restore.scm" >"$out/seed.log" 2>&1
client_status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/build-slots.scm" >"$out/client.log" 2>&1 || client_status=$?
printf '%s\n' "$client_status" > "$out/client-status"
cat "$out/client.log"
exit "$client_status"
