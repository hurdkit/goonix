#!/usr/bin/env bash
# Regression: a derivation's input is read only when its name is a store path,
# and for resolution only when it is valid.  Run against a fresh private store;
# GOONIX_HS_DAEMON names another daemon to run it under.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/derivation-inputs}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-180}
export GUILE_AUTO_COMPILE=0
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc"
# The daemon signs the record of a content-addressed build.
cp "$root/tests/keys/openpgp/signing-key.sec" \
  "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
chmod 400 "$fixture/etc/signing-key.sec"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GOONIX_DERIVATION_INPUTS_FIXTURE="$fixture"
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT
goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --disable-chroot --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
  > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/derivation-inputs.scm" > "$fixture/client.log" 2>&1 || status=$?
cat "$fixture/client.log"
test "$status" -eq 0
grep -F 'derivation inputs: PASS' "$fixture/client.log"
