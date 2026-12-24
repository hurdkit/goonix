#!/usr/bin/env bash
# Regression: every build hook which the daemon starts is stopped, and waited
# for, by the time nothing can offer it a build.  The goals of a request offer
# their builds at the same time, each with a hook of its own, and the request
# keeps one of those which decline.  The others were dropped: never waited for,
# and so left as zombies.
#
# Usage: offload-hooks.sh [DAEMON]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
fixture=$(mktemp -d /tmp/goonix-offload-hooks-XXXXXX)
pid= scope= other= other_scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$other"; then goonix_stop_capped "$other" "$other_scope" || true; fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || true; fi
  if test "$status" -ne 0; then
    tail -40 "$fixture/daemon.log" 2>/dev/null || true
  fi
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture" 2>/dev/null || true
  return "$status"
}
trap cleanup EXIT

helper=$root/daemon/test/offload/hooks-helper.sh
export OFFLOAD_HOOKS_DIR="$fixture/hooks"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/s"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUILE_AUTO_COMPILE=0
export GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY" \
  "$GUIX_CONFIGURATION_DIRECTORY" "$OFFLOAD_HOOKS_DIR"

goonix_start_capped "$root/pre-inst-env" env GUIX="$helper" GOONIX_OFFLOAD_PROGRAM="$helper" \
  "$daemon" --disable-chroot --no-substitutes --listen="$GUIX_DAEMON_SOCKET" \
  >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1000); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid"
  sleep .01
done
test -S "$GUIX_DAEMON_SOCKET"

client() { # case
  goonix_run_capped "$root/pre-inst-env" timeout 120 guile --no-auto-compile \
    "$root/daemon/test/offload-hooks.scm" "$1"
}

# The state of each hook of the case which is still there: running or a zombie.
# One which the daemon has lost goes by itself after 10 s without an offer, and
# then stays a zombie.
left() {
  local hook state i
  for hook in $(cat "$OFFLOAD_HOOKS_DIR/pids"); do
    state=
    for i in $(seq 1 150); do
      state=$(sed 's/.*) //' "/proc/$hook/stat" 2>/dev/null | cut -c1) || true
      test -z "$state" -o "$state" = Z && break
      sleep .1
    done
    test -z "$state" || printf ' %s is %s;' "$hook" "$state"
  done
}

failed=0
judge() { # case hooks-at-least outcome
  local started remaining
  started=$(wc -l <"$OFFLOAD_HOOKS_DIR/pids")
  remaining=$(left)
  if test "$3" = 0 && test -z "$remaining" && test "$started" -ge "$2"; then
    echo "PASS $1: $started hooks started, none left"
  else
    echo "FAIL $1: request $3, $started hooks started (at least $2), left:${remaining:- none}"
    failed=1
  fi
}

for case in declined accepted failed cancelled; do
  : >"$OFFLOAD_HOOKS_DIR/pids"
  outcome=0
  client "$case" >"$fixture/$case.log" 2>&1 || outcome=$?
  test "$outcome" = 0 || tail -5 "$fixture/$case.log"
  judge "$case" 2 "$outcome"
done

# The client which started a goal goes while the hook is being asked; the goal
# goes on for the other, and its hook declines after that.
: >"$OFFLOAD_HOOKS_DIR/pids"
goonix_start_capped "$root/pre-inst-env" timeout 120 guile --no-auto-compile \
  "$root/daemon/test/offload-hooks.scm" outlived >"$fixture/first.log" 2>&1
other=$GOONIX_TEST_PID other_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 6000); do
  test -s "$OFFLOAD_HOOKS_DIR/pids" && break
  kill -0 "$other"
  sleep .01
done
client outlived >"$fixture/second.log" 2>&1 &
second=$!
sleep 4
goonix_stop_capped "$other" "$other_scope"
other=
outcome=0
wait "$second" || outcome=$?
test "$outcome" = 0 || tail -5 "$fixture/second.log"
judge outlived 1 "$outcome"

if test -s "$OFFLOAD_HOOKS_DIR/overlap"; then
  echo "FAIL a hook is asked about one build at a time:"
  cut -c1-160 "$OFFLOAD_HOOKS_DIR/overlap"
  failed=1
else
  echo "PASS a hook is asked about one build at a time"
fi
exit "$failed"
