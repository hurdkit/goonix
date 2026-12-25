#!/usr/bin/env bash
# A real failed build must report its own error and clean its sibling's work.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
# check-local builds the daemon but not necessarily its Guix client.  This
# test drives that client explicitly; never resolve the source guix/ directory.
if test ! -x "$root/scripts/guix"; then
  goonix_run_capped make -C "$root" scripts/guix
fi
test -x "$root/scripts/guix" || {
  echo 'FAIL: build-tree Guix client is unavailable: scripts/guix' >&2
  exit 1
}
# The clients use --no-auto-compile.  Require the same complete, current
# compiled module set as the other daemon gates; otherwise Guix interprets
# package modules instead of exercising the built client's semantics.
. "$root/goonix-ca6/gate-lib.sh"
goonix_gate_require_compiled "$root"
fixture=$(mktemp -d /tmp/goonix-failed-build-cleanup.XXXXXX)
out=$fixture/results
mkdir -p "$out"
pid= scope= phase=fixture client_rc=not-started build_started=not-started
client_pid= client_scope= client_reaped= watchdog_pid=
client_timeout=${GOONIX_CLEANUP_CLIENT_TIMEOUT:-600}
startup_timeout=${GOONIX_CLEANUP_STARTUP_TIMEOUT:-120}
test_started=$(date +%s)
client_started=
ordering=${GOONIX_CLEANUP_ORDERING:-controlled}
case "$ordering" in controlled|immediate) ;; *) echo "unknown ordering: $ordering" >&2; exit 2;; esac

snapshot_process() {
  local process=$1 task
  printf '\nPROCESS %s\n' "$process"
  ps -p "${process#/proc/}" -o pid,ppid,stat,wchan:32,etime,time,args || true
  printf '%s\n' '--- kernel thread waits ---'
  for task in "$process"/task/*; do
    test -r "$task/stat" || continue
    printf 'tid=%s comm=' "${task##*/}"
    cat "$task/comm" 2>/dev/null || true
    printf 'wchan='
    cat "$task/wchan" 2>/dev/null || true
    printf '\n'
    cat "$task/stack" 2>/dev/null || true
  done
  printf '%s\n' '--- open descriptors ---'
  ls -l "$process/fd" 2>/dev/null || true
}

snapshot() {
  local reason=$1 process
  printf 'FAILURE SNAPSHOT: %s\n' "$reason"
  {
    printf 'phase=%s client_rc=%s build_started=%s elapsed=%s\n' \
      "$phase" "$client_rc" "$build_started" "$(( $(date +%s) - test_started ))"
    printf 'test_elapsed=%ss\n' "$(( $(date +%s) - test_started ))"
    printf '%s\n' '--- daemon launcher and descendants ---'
    if test -n "${GOONIX_CLEANUP_CLIENT_PID:-}"; then
      ps -p "$GOONIX_CLEANUP_CLIENT_PID" -o pid,ppid,stat,wchan:32,etime,time,args || true
      pstree -alp "$GOONIX_CLEANUP_CLIENT_PID" 2>/dev/null || true
    fi
    ps -p "$pid" -o pid,ppid,stat,wchan:32,etime,time,args || true
    pstree -alp "$pid" 2>/dev/null || true
    printf '%s\n' '--- daemon scopes ---'
    systemctl --user status "$scope" --no-pager -l 2>/dev/null || true
    printf '%s\n' '--- fixture and daemon processes ---'
    for process in /proc/[0-9]*; do
      test -r "$process/cmdline" || continue
      if tr '\0' ' ' < "$process/cmdline" | grep -F -e "$fixture" -e "$daemon" >/dev/null; then
        snapshot_process "$process"
      fi
    done
    printf '%s\n' '--- builder markers ---'
    for name in failing sleeper; do
      for suffix in pid work output; do
        if test -e "$fixture/$name.$suffix"; then
          printf '%s.%s=' "$name" "$suffix"
          cat "$fixture/$name.$suffix"
          printf '\n'
        else
          printf '%s.%s=MISSING\n' "$name" "$suffix"
        fi
      done
      if test -e "$fixture/$name-started"; then
        printf '%s-started=' "$name"
        cat "$fixture/$name-started"
        printf '\n'
      else
        printf '%s-started=MISSING\n' "$name"
      fi
    done
      printf '%s\n' '--- builder exit ordering markers ---'
    for name in failing-exiting failing-released; do
      if test -e "$fixture/$name"; then
        printf '%s=' "$name"
        cat "$fixture/$name"
        printf '\n'
      else
        printf '%s=MISSING\n' "$name"
      fi
    done
    printf '%s\n' '--- build directories ---'
    find "$fixture/var/build" -maxdepth 3 -printf '%y %m %p\n' 2>/dev/null || true
    printf '%s\n' '--- output lock files ---'
    find "$fixture/store" -name '*.lock' -printf '%p\n' 2>/dev/null || true
    printf '%s\n' '--- kernel POSIX locks ---'
    cat /proc/locks || true
    printf '%s\n' '--- open fixture files and lock owners ---'
    lsof -nP +D "$fixture" 2>/dev/null || true
    printf '%s\n' '--- fixture setup log ---'
    cat "$out/setup.log" 2>/dev/null || true
    printf '%s\n' '--- daemon log ---'
    cat "$out/daemon.log" 2>/dev/null || true
    printf '%s\n' '--- client log ---'
    cat "$out/client.log" 2>/dev/null || true
  } > "$out/failure-snapshot.txt" 2>&1
  cat "$out/failure-snapshot.txt"
}

cleanup() {
  status=$?
  trap - EXIT
  if test -n "$watchdog_pid"; then
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
  fi
  if test "$status" -ne 0; then
    printf 'FAIL: phase=%s status=%s elapsed=%ss\n' \
      "$phase" "$status" "$(( $(date +%s) - test_started ))" >&2
    if test "$phase" = client; then
      if test "$build_started" = not-started; then
        client_elapsed=$(( $(date +%s) - client_started ))
      else
        client_elapsed=$(( $(date +%s) - build_started ))
      fi
      printf 'CLIENT RESULT: status=%s elapsed=%ss timeout=%ss\n' \
        "$client_rc" "$client_elapsed" "$client_timeout" >&2
      if test "$client_rc" = 124 && test "$build_started" != not-started; then
        printf 'CLIENT TIMEOUT: no failed-build answer after %ss\n' "$client_timeout" >&2
      fi
    fi
    # A timed-out client still owns its launcher scope.  Stop it first so
    # the snapshot sees the post-cancellation daemon, then stop the daemon.
    if test "$client_rc" = 124 && test -n "$client_pid" && test -z "$client_reaped"; then
      goonix_stop_capped "$client_pid" "$client_scope" || true
      client_reaped=1
    fi
    snapshot "$phase"
  fi
  if test -n "$client_pid" && test -z "$client_reaped"; then
    goonix_stop_capped "$client_pid" "$client_scope" || status=$?
  fi
  touch "$fixture/release-sleeper"
  exec 9>&- 2>/dev/null || true
  exec 8>&- 2>/dev/null || true
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || status=$?; fi
  if test "$status" -eq 0; then
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  else
    printf 'failed-build cleanup fixture retained at %s\n' "$fixture" >&2
  fi
  return "$status"
}
trap cleanup EXIT
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-900}
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GUILE_AUTO_COMPILE=0 GOONIX_CLEANUP_FIXTURE="$fixture"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$out"
mkfifo "$fixture/tick" "$fixture/release-failing"
exec 9<>"$fixture/tick"
exec 8<>"$fixture/release-failing"
phase=daemon-start
goonix_start_capped "$root/pre-inst-env" bash -c 'exec 8<&- 9<&-; exec "$@"' _ "$daemon" \
  --disable-chroot --no-substitutes --no-offload --max-jobs=2 \
  --listen="$GUIX_DAEMON_SOCKET" > "$out/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid"
  sleep .01
done
test -S "$GUIX_DAEMON_SOCKET"
phase=fixture-client
export GOONIX_TEST_TIMEOUT=600
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/failed-build-cleanup.scm" > "$out/setup.log" 2>&1
cat "$out/setup.log"
grep -F 'CLEANUP_FIXTURE_READY' "$out/setup.log"
failing_drv=$(cat "$fixture/failing.drv")
sleeper_drv=$(cat "$fixture/sleeper.drv")
test -s "$fixture/failing.output"
test -s "$fixture/sleeper.output"
# Start the real client first; its two builders must be running before the
# failing one is released.  A foreground wait here would deadlock the fixture.
phase=client
client_started=$(date +%s)
build_started=not-started
export GOONIX_TEST_TIMEOUT=$((client_timeout + startup_timeout + 60))
goonix_start_capped "$root/pre-inst-env" bash -c 'exec 8<&- 9<&-; exec "$@"' _ "$root/scripts/guix" build --no-grafts --no-substitutes \
  --no-offload --max-jobs=2 "$failing_drv" "$sleeper_drv" \
  > "$out/client.log" 2>&1
client_pid=$GOONIX_TEST_PID
client_scope=$GOONIX_TEST_SCOPE
export GOONIX_CLEANUP_CLIENT_PID="$client_pid"
phase=release-failing
for ((i = 0; i < startup_timeout * 10; i++)); do
  if test -s "$fixture/failing-exiting" && test -s "$fixture/sleeper-started"; then
    break
  fi
  kill -0 "$pid" || { echo 'FAIL: daemon exited before failing-builder release' >&2; exit 1; }
  if ! kill -0 "$client_pid" 2>/dev/null; then
    wait "$client_pid" || client_rc=$?
    client_reaped=1
    printf 'FAIL: client exited before builders started: status=%s elapsed=%ss\n' \
      "$client_rc" "$(( $(date +%s) - client_started ))" >&2
    exit 1
  fi
  sleep .1
done
test -s "$fixture/failing-exiting" || {
  phase=client
  printf 'CLIENT STARTUP TIMEOUT: builders not ready after %ss\n' \
    "$startup_timeout" >&2
  exit 124
}
test -s "$fixture/sleeper-started" || {
  echo 'FAIL: sleeper did not reach its marker before failing builder release' >&2; exit 1; }
build_started=$(date +%s)
grep -a 'building .*cleanup-.*\.drv' "$out/client.log" >/dev/null || {
  echo 'FAIL: no real client build request was logged' >&2; exit 1; }
printf 'BUILD REQUEST OBSERVED: both builders active\n'
if test "$ordering" = controlled; then
  printf '\n' >&8
  printf 'deterministic ordering: both builders active, failing builder released\n'
else
  printf 'deterministic ordering: both builders active, failing builder already exiting\n'
fi
# guix build returns the failed derivation's error, not a runtime exception.
phase=client
# The watchdog stops only the client scope.  The main shell then waits for
# and reaps that client, so a client which finishes near the deadline cannot
# be mistaken for an unfinished watchdog.
(
  sleep "$client_timeout"
  printf 'CLIENT TIMEOUT: no failed-build answer after %ss\n' \
    "$client_timeout" > "$out/build-expired"
  if test -n "$client_scope"; then
    systemctl --user stop "$client_scope" 2>/dev/null || true
  else
    kill "$client_pid" 2>/dev/null || true
  fi
) &
watchdog_pid=$!
set +e
wait "$client_pid"
client_rc=$?
set -e
client_reaped=1
kill "$watchdog_pid" 2>/dev/null || true
wait "$watchdog_pid" 2>/dev/null || true
watchdog_pid=
if test -e "$out/build-expired" || test "$client_rc" -ge 128; then
  client_rc=124
fi
client_elapsed=$(( $(date +%s) - build_started ))
printf 'CLIENT RESULT: status=%s elapsed=%ss timeout=%ss\n' \
  "$client_rc" "$client_elapsed" "$client_timeout"
cat "$out/client.log"
if test "$client_rc" = 124; then
  printf 'CLIENT TIMEOUT: no failed-build answer after %ss\n' "$client_timeout" >&2
  exit 124
fi
test "$client_rc" -ne 0 || {
  echo 'FAIL: failed-build client unexpectedly succeeded' >&2; exit 1; }
expected="build of \`$failing_drv' failed"
grep -F "$expected" "$out/client.log" || {
  echo 'FAIL: client did not report the failed derivation' >&2; exit 1; }
if grep -F 'MVar' "$out/client.log"; then
  echo 'FAIL: failed build was hidden by an MVar error' >&2
  exit 1
fi
printf 'client error names failed derivation without MVar: PASS\n'
phase=builder-processes
# The fixture proves both real builders were active before the failure.
for name in failing sleeper; do
  for suffix in pid work; do
    test -s "$fixture/$name.$suffix" || {
      echo "FAIL: missing builder marker: $name.$suffix" >&2; exit 1; }
  done
done
test -s "$fixture/sleeper-started" || {
  echo 'FAIL: sleeper did not start' >&2; exit 1; }
test -s "$fixture/failing-started" || {
  echo 'FAIL: failing builder did not start' >&2; exit 1; }
test -s "$fixture/failing-released" || {
  echo 'FAIL: failing builder did not exit through its release point' >&2; exit 1; }
failing_pid=$(cat "$fixture/failing.pid")
sleeper_pid=$(cat "$fixture/sleeper.pid")
failing_work=$(cat "$fixture/failing.work")
sleeper_work=$(cat "$fixture/sleeper.work")
marker=$(cat "$fixture/marker")
for builder in "$failing_pid" "$sleeper_pid"; do
  if kill -0 "$builder" 2>/dev/null; then
    echo "FAIL: builder survived failed build: $builder" >&2
    exit 1
  fi
done
survivor=
for process in /proc/[0-9]*; do
  test "${process##*/}" = "$$" && continue
  if test -r "$process/cmdline" && tr '\0' ' ' < "$process/cmdline" | grep -F "$marker" >/dev/null; then
    survivor=$process
    tr '\0' ' ' < "$process/cmdline"
    echo
  fi
done
if test -n "$survivor"; then
  echo "FAIL: sleeping builder command line survived failed build: $survivor" >&2
  exit 1
fi
printf 'no builder process survives failed build: PASS\n'
phase=build-directories
for work in "$failing_work" "$sleeper_work"; do
  case "$work" in "$fixture/var/build"/goonix-build-*) ;; *)
    echo "FAIL: unexpected build directory path: $work" >&2; exit 1;; esac
  test ! -e "$work" || { echo "FAIL: build directory survived: $work" >&2; exit 1; }
done
printf 'neither build directory survives failed build: PASS\n'
phase=output-locks
# Probe the actual POSIX locks.  Missing lock files are also clean; a fresh
# nonblocking exclusive lock must succeed if a file was retained.
for name in failing sleeper; do
  output=$(cat "$fixture/$name.output")
  lock=$output.lock
  if test -e "$lock"; then
    perl -Mstrict -Mwarnings -MFcntl=F_SETLK,F_WRLCK -e '
      open my $fd, "+<", $ARGV[0] or die $!;
      my $lock = pack("s s l l i", F_WRLCK, 0, 0, 0, 0);
      fcntl($fd, F_SETLK, $lock) or die "FAIL: output lock is still held\n";
    ' "$lock"
    rm -f "$lock"
  fi
  test ! -e "$output" || { echo "FAIL: partial output survived: $output" >&2; exit 1; }
done
printf 'neither output lock is held after failed build: PASS\n'
phase=daemon-survival
kill -0 "$pid" || { echo 'FAIL: daemon died after failed-build cleanup' >&2; exit 1; }
printf 'daemon remains alive after failed-build cleanup: PASS\n'
phase=complete
printf 'failed-build client and cleanup regression: PASS\n'
