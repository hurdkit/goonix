#!/usr/bin/env bash
# A known derivation must realise outputs requested by a later dependant.
set -euo pipefail
root=$(CDPATH -P -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
fixture=$(mktemp -d /tmp/goonix-wanted-outputs.XXXXXX)
pid= scope=
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-300}
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GUILE_AUTO_COMPILE=0 GOONIX_WANTED_OUTPUTS_FIXTURE="$fixture"
cleanup() {
  status=$?
  trap - EXIT
  if test "$status" -ne 0; then
    printf 'wanted-outputs fixture retained at %s\n' "$fixture" >&2
    cat "$fixture/daemon.log" 2>/dev/null || true
  fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || status=$?; fi
  if test "$status" -eq 0; then
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  fi
  return "$status"
}
trap cleanup EXIT
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --disable-chroot --no-substitutes --no-offload --max-jobs=1 \
  --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid"
  sleep .01
done
test -S "$GUIX_DAEMON_SOCKET"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/seed-restore.scm" > "$fixture/seed.log" 2>&1
set +e
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/wanted-outputs.scm" > "$fixture/client.log" 2>&1
rc=$?
set -e
cat "$fixture/client.log"
if test "$rc" -ne 0; then exit "$rc"; fi
grep -F 'daemon widens wanted outputs for a known derivation: PASS' \
  "$fixture/client.log"
