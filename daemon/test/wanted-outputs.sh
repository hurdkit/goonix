#!/usr/bin/env bash
# A known derivation must realise outputs requested by a later dependant.
set -euo pipefail
root=$(CDPATH= cd -P -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
fixture=$(mktemp -d /tmp/goonix-wanted-outputs.XXXXXX)
pid= scope= server_pid= client= client_scope=
# A limit of this case's own for each step.  A gate exports its limit for the
# whole run, and a request which waited that long was ended with everything
# else, with no word of where it stood.
limit=${WANTED_OUTPUTS_LIMIT:-480}
export GOONIX_TEST_TIMEOUT=$limit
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
# A process and what it started: where each thread sleeps, and the sockets and
# pipes over which another process can be waiting for it.
show() {
  local p t
  for p in "$@"; do
    test -n "$p" && test -e "/proc/$p" || continue
    echo "process $p: $(tr '\0' ' ' < "/proc/$p/cmdline" | cut -c1-200)"
    for t in "/proc/$p/task"/*; do
      echo "  thread ${t##*/}: $(sed -n 's/^State:[[:space:]]*//p' "$t/status"), in $(cat "$t/wchan" 2>/dev/null)"
    done
    ls -l "/proc/$p/fd" 2>/dev/null | sed -n 's/.* \([0-9]*\) -> \(\(socket\|pipe\).*\)/  fd \1 \2/p'
    show $(cat "/proc/$p/task"/*/children 2>/dev/null)
  done
}
cleanup() {
  status=$?
  trap - EXIT
  touch "$fixture/release-shared"
  exec 9>&- 2>/dev/null || true
  if test "$status" -ne 0; then
    printf 'wanted-outputs fixture retained at %s\n' "$fixture" >&2
    cat "$fixture/daemon.log" "$fixture/substituter.log" 2>/dev/null || true
  fi
  if test -n "$client"; then goonix_stop_capped "$client" "$client_scope" || status=$?; fi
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
# The daemon outlasts the steps, so that it is still there to be looked at.
GOONIX_TEST_TIMEOUT=$((limit * 4)) goonix_start_capped "$root/pre-inst-env" "$daemon" \
  --disable-chroot --no-offload --max-jobs=1 \
  --substitute-urls="$GUIX_BINARY_SUBSTITUTE_URL" \
  --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid"
  sleep .01
done
test -S "$GUIX_DAEMON_SOCKET"
echo 'wanted-outputs: seed'
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/seed-restore.scm" > "$fixture/seed.log" 2>&1
echo 'wanted-outputs: setup'
GOONIX_WANTED_OUTPUTS_PHASE=setup goonix_run_capped "$root/pre-inst-env" \
  guile --no-auto-compile "$root/daemon/test/wanted-outputs.scm" \
  > "$fixture/setup.log" 2>&1
"$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/wanted-outputs-substituter.scm" \
  "$fixture/substituter-data/port" "$fixture/release-bin" \
  > "$fixture/substituter.log" 2>&1 &
server_pid=$!
for i in $(seq 1 6000); do
  test -s "$fixture/substituter-data/port" && break
  kill -0 "$server_pid"
  sleep .01
done
test -s "$fixture/substituter-data/port"
echo 'wanted-outputs: request'
set +e
# In the background, so that both sides can be looked at while they wait.
GOONIX_WANTED_OUTPUTS_PHASE=request GOONIX_TEST_TIMEOUT=$((limit * 2)) goonix_start_capped \
  "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/wanted-outputs.scm" \
  > "$fixture/client.log" 2>&1
client=$GOONIX_TEST_PID client_scope=$GOONIX_TEST_SCOPE
end=$((SECONDS + limit))
while kill -0 "$client" 2>/dev/null && test "$SECONDS" -lt "$end"; do sleep .2; done
if kill -0 "$client" 2>/dev/null; then
  echo "wanted-outputs: the request has not ended after $limit s"
  echo '--- the client'; show "$client"
  echo '--- the daemon'; show "$pid"
  echo '--- the substituter'; show "$server_pid"
  rc=124
else
  wait "$client"
  rc=$?
  client=
fi
set -e
cat "$fixture/client.log"
if test "$rc" -ne 0; then exit "$rc"; fi
grep -F 'daemon widens wanted outputs for a known derivation: PASS' \
  "$fixture/client.log"
