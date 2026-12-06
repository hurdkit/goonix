#!/usr/bin/env bash
# A known derivation must realise outputs requested by a later dependant.
set -euo pipefail
root=$(CDPATH= cd -P -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
fixture=$(mktemp -d /tmp/goonix-wanted-outputs.XXXXXX)
pid= scope= server_pid=
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-300}
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GUILE_AUTO_COMPILE=0 GOONIX_WANTED_OUTPUTS_FIXTURE="$fixture"
export GUIX_BINARY_SUBSTITUTE_URL="file://$fixture/substituter-data"
export GUIX_ALLOW_UNAUTHENTICATED_SUBSTITUTES=yes
export XDG_CACHE_HOME="$fixture/cache"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/substituter-data" "$fixture/cache"
mkfifo "$fixture/tick"
exec 9<>"$fixture/tick"
cleanup() {
  status=$?
  trap - EXIT
  touch "$fixture/release-shared"
  exec 9>&- 2>/dev/null || true
  if test "$status" -ne 0; then
    printf 'wanted-outputs fixture retained at %s\n' "$fixture" >&2
    cat "$fixture/daemon.log" 2>/dev/null || true
  fi
  if test -n "$server_pid"; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || status=$?; fi
  if test "$status" -eq 0; then
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  fi
  return "$status"
}
trap cleanup EXIT
goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --disable-chroot --no-offload --max-jobs=1 \
  --substitute-urls="$GUIX_BINARY_SUBSTITUTE_URL" \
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
GOONIX_WANTED_OUTPUTS_PHASE=setup goonix_run_capped "$root/pre-inst-env" \
  guile --no-auto-compile "$root/daemon/test/wanted-outputs.scm" \
  > "$fixture/setup.log" 2>&1
"$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/wanted-outputs-substituter.scm" \
  "$fixture/substituter-data/port" "$fixture/release-bin" \
  > "$fixture/substituter.log" 2>&1 &
server_pid=$!
for i in $(seq 1 300); do
  test -s "$fixture/substituter-data/port" && break
  kill -0 "$server_pid"
  sleep .01
done
test -s "$fixture/substituter-data/port"
set +e
GOONIX_WANTED_OUTPUTS_PHASE=request goonix_run_capped "$root/pre-inst-env" \
  guile --no-auto-compile "$root/daemon/test/wanted-outputs.scm" > "$fixture/client.log" 2>&1
rc=$?
set -e
cat "$fixture/client.log"
if test "$rc" -ne 0; then exit "$rc"; fi
grep -F 'daemon widens wanted outputs for a known derivation: PASS' \
  "$fixture/client.log"
