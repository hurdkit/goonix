#!/usr/bin/env bash
# The daemon's peak memory does not grow with the size of what it registers.
# Each case is a registration of 256 MiB by a daemon of its own, whose peak is
# held against a bound.  What a build made is read in pieces: a bound well
# below its size.  What a client uploads the daemon holds in memory, as the C++
# one does, and twice while it joins the pieces in which it came: a bound of
# three times its size.  What a client imports, items of 512 MiB and of many
# files, is written as it is read, under the bound of what a build made; an
# import which is refused leaves nothing in the store.  The client is
# memory-bound.scm, which also checks the registered hash and size.
#
# Usage: memory-bound.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
work=${2:-$root/.scratch/memory-bound}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

# The peak is read from /proc, as Linux writes it.
if test "$(uname -s)" = GNU; then
  echo 'SKIP: memory-bound (no peak memory to be read on GNU/Hurd)'
  exit 77
fi

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

clear_away() { # DIRECTORY
  if test -e "$1"; then chmod -R u+rwX "$1" 2>/dev/null || true; rm -rf "$1"; fi
}

# A case and its bound in MiB.
cases='resolved:192 ca-file:192 ca-tree:192 upload-file:768 upload-tree:768
  import-file:192 import-tree:192 import-refused:192'

clear_away "$work"
mkdir -p "$work"
status=0
for entry in $cases; do
  name=${entry%%:*} bound=${entry##*:}
  fixture=$work/$name
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/in"
  cp "$root/tests/keys/openpgp/signing-key.sec" "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
  chmod 400 "$fixture/etc/signing-key.sec"
  case $name in
    upload-file) head -c 268435456 /dev/zero >"$fixture/in/$name" ;;
    import-file | import-refused) head -c 536870912 /dev/zero >"$fixture/in/$name" ;;
    import-tree)
      for d in $(seq 0 63); do
        mkdir -p "$fixture/in/$name/$d"
        head -c 4194304 /dev/zero | split -b 32768 -a 3 - "$fixture/in/$name/$d/f"
      done ;;
    upload-tree)
      for d in $(seq 0 15); do
        mkdir -p "$fixture/in/$name/$d"
        for f in $(seq 0 15); do
          { echo "$d $f"; head -c 1048576 /dev/zero; } >"$fixture/in/$name/$d/$f"
        done
      done ;;
  esac
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache"

  goonix_start_capped "$root/pre-inst-env" bash -c 'echo $$ >"$0" && exec "$@"' \
    "$fixture/daemon.pid" "$daemon" --disable-chroot --no-substitutes --no-offload \
    --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"

  ok=1
  MEMORY_BOUND_CASE=$name MEMORY_BOUND_INPUT="$fixture/in" \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/memory-bound.scm" >"$fixture/client.log" 2>&1 || ok=0
  grep -E '^(REGISTERED|REFUSED|FAILED) ' "$fixture/client.log" || true
  # No peak to be read when the daemon is gone, which fails the case.
  peak=$(awk '/^VmHWM/ { print int($2 / 1024) }' "/proc/$(cat "$fixture/daemon.pid")/status" 2>/dev/null) || peak=
  goonix_stop_capped "$pid" "$scope"
  pid=

  if test "$ok" = 0; then
    echo "FAIL $name"; status=1
    tail -n 20 "$fixture/client.log"; tail -n 10 "$fixture/daemon.log" >&2
  elif test -z "$peak"; then
    echo "FAIL $name: the daemon is gone"; status=1
  elif test "$peak" -gt "$bound"; then
    echo "FAIL $name: peak $peak MiB, bound $bound MiB"; status=1
  else
    echo "PASS $name: peak $peak MiB, bound $bound MiB"
  fi
  clear_away "$fixture"
done
exit "$status"
