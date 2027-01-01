#!/usr/bin/env bash
# Real engine concurrency: no elapsed-time success assertion.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/hs4-engine-scheduler}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GUILE_AUTO_COMPILE=0 HS4_SCHEDULER_FIXTURE="$fixture"
pid= scope= tick_writer=
seed_pid= seed_scope= seed_status=not-started daemon_status= first=
start_logged() {
  # A daemon can take longer to exit than its client. Keep timeout's
  # signal reports in order, independently of the two command logs.
  local role=$1
  shift
  ln -s "$root/pre-inst-env" "$fixture/$role"
  goonix_start_capped --verbose "$fixture/$role" bash -c 'exec "$@" 2>&1' -- "$@" \
    >"$fixture/$role.log" 2>>"$fixture/limits.log"
}
report_status() {
  printf '%s: %s exit status %s' "$mode" "$1" "$2" >&2
  if test "$2" = 124; then
    printf ' (time limit %s expired)' "$GOONIX_TEST_TIMEOUT" >&2
  fi
  printf '\n' >&2
}
cleanup() {
  local rc=$?
  if ((rc)) && test -s "$fixture/limits.log"; then
    cat "$fixture/limits.log" >&2
  fi
  test -z "$tick_writer" || exec 9>&-
  if test -n "$seed_pid"; then
    goonix_stop_capped "$seed_pid" "$seed_scope"
    seed_status=$GOONIX_TEST_STATUS
  fi
  if test -n "$pid"; then
    goonix_stop_capped "$pid" "$scope"
    daemon_status=$GOONIX_TEST_STATUS
  fi
  if ((rc)); then
    printf '%s: first observed exit before cleanup: %s\n' "$mode" "${first:-unknown}" >&2
    report_status seed "$seed_status"
    report_status daemon "${daemon_status:-not-started}"
  fi
  exit "$rc"
}
trap cleanup EXIT
run_mode() {
  mode=$1
  seed_status=not-started daemon_status= first=
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  rm -f "$fixture/tick"
  mkfifo "$fixture/tick"
  exec 9<>"$fixture/tick"
  tick_writer=1
  start_logged daemon "$daemon" --disable-chroot --no-substitutes --listen="$GUIX_DAEMON_SOCKET"
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  # Observe the first exit before the trap stops the other process.
  start_logged seed guile --no-auto-compile "$root/daemon/test/seed-restore.scm"
  seed_pid=$GOONIX_TEST_PID seed_scope=$GOONIX_TEST_SCOPE
  local finished status=0
  wait -n -p finished "$pid" "$seed_pid" || status=$?
  if test "$finished" = "$pid"; then
    first=daemon daemon_status=$status pid=
    # Let the bounded seed client report its own result after disconnect.
    seed_status=0
    wait "$seed_pid" || seed_status=$?
    seed_pid=
    if ((status == 0)); then return 1; fi
    return "$status"
  fi
  first=seed seed_status=$status seed_pid=
  if ((status)); then return "$status"; fi
  HS4_SCHEDULER_MODE=$mode goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/engine-scheduler.scm" >"$fixture/client.log" 2>&1
  grep -F "HS-4 $mode independent builders: PASS" "$fixture/client.log"
  if test "$mode" = serial; then
    order=$(cat "$fixture/events")
    case "$order" in
      $'left\nleft-end\nright\nright-end'|$'right\nright-end\nleft\nleft-end') ;;
      *) printf 'serial builder intervals overlap: %s\n' "$order" >&2; exit 1;;
    esac
  fi
  exec 9>&-
  tick_writer=
  goonix_stop_capped "$pid" "$scope"
  daemon_status=$GOONIX_TEST_STATUS
  pid= scope=
  if ((daemon_status == 124)); then return 124; fi
}
run_mode parallel
run_mode serial
