#!/usr/bin/env bash
# Regression: writing store items must not leak file descriptors.
# Usage: fd-leak.sh [DAEMON] [FIXTURE]
# Starts DAEMON (default the Haskell daemon under test) under a low descriptor
# limit (prlimit --nofile=64:64), writes 200 distinct items through one
# connection, builds a trivial derivation, and asserts the daemon's open fd
# count after the loop is close to its count before.  Fails on a daemon whose
# writeBytes leaks (EMFILE during the loop); passes with the bracket fix.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/hs-fd-leak}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export HS_FD_FIXTURE="$fixture" GUIX="$root/scripts/guix"
export GUILE_AUTO_COMPILE=0
rm -f "$GUIX_DAEMON_SOCKET"
test ! -e "$GUIX_DAEMON_SOCKET"
# Low descriptor limit on the daemon only; the client keeps the normal limit.
# The Haskell runtime holds a few descriptors for every processor it uses, more
# than the limit on a machine with many: give it two, so that the limit is about
# the items written.  The C++ daemon ignores the variable.
limit=(prlimit --nofile=64:64 --)
if test "$(uname -s)" = GNU; then
  # The limit does not survive exec here. The test preload applies it in
  # the daemon and reports the limits it read back.
  preload=${GOONIX_TEST_NOFILE_SHIM:-$fixture/limit.so}
  if test -z "${GOONIX_TEST_NOFILE_SHIM:-}"; then
    goonix_run_capped "${CC:-cc}" -shared -fPIC -o "$preload" \
      "$root/daemon/test/differential/fd-leak-limit.c"
  fi
  limit=(env GOONIX_TEST_NOFILE=64:64 LD_PRELOAD="$preload")
fi
GHCRTS=-N2 goonix_start_capped "${limit[@]}" \
  "$root/pre-inst-env" "$daemon" --disable-chroot --listen="$GUIX_DAEMON_SOCKET" \
  >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID
daemon_scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$daemon_scope"' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
write_loop() {
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/fd-leak.scm"
}
if test "$(uname -s)" = GNU; then
  grep -Fx 'test-nofile: the daemon starts with: soft 64, hard 64' "$fixture/daemon.log"
  write_loop
  echo 'SKIP: descriptor count delta (no /proc/PID/fd on the Hurd)'
  exit 0
fi
# The launcher also has the socket on its command line. Count only the
# process running the daemon executable.
daemon_pid=
for p in $(pgrep -f -- guix-daemon); do
  if test "/proc/$p/exe" -ef "$daemon" &&
     grep -Fzxq -- "--listen=$GUIX_DAEMON_SOCKET" "/proc/$p/cmdline"; then
    daemon_pid=$p
    break
  fi
done
test -n "$daemon_pid"
fd_count() {
  local count
  count=$(ls -1 "/proc/$daemon_pid/fd" | wc -l) || return 1
  test "$count" -gt 0 || { echo "empty descriptor list for $daemon_pid" >&2; return 1; }
  echo "$count"
}
before=$(fd_count)
printf 'daemon pid=%s fd-before=%s\n' "$daemon_pid" "$before"
write_loop
after=$(fd_count)
printf 'fd-after=%s\n' "$after"
# A flat count proves no per-write leak.  Allow a small slack for transient
# sockets/locks, but a leak adds ~200 descriptors (one per item).
delta=$((after - before))
if test "$delta" -lt 0; then delta=$((-delta)); fi
printf 'fd-delta=%s\n' "$delta"
test "$delta" -le 16
printf 'fd-leak descriptor-count: PASS (before=%s after=%s delta=%s)\n' "$before" "$after" "$delta"
