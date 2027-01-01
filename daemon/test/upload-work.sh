#!/usr/bin/env bash
# The work which an upload costs the daemon grows as the upload does.  Twice as
# many entries in a directory may take at most 2.8 times as much; an archive
# whose nodes are joined to those around them takes nearly four times.  The
# work is what the Haskell runtime counts, the bytes allocated (-S, a line for
# each collection), and not the time.  The client is memory-bound.scm, which
# checks the registered hash and size too.
#
# Usage: upload-work.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
work=${2:-$root/.scratch/upload-work}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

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

# Only the Haskell daemon counts its work.  Another one is told by what it
# holds: a program in machine code without that runtime.  Anything else is run,
# and fails if nothing is counted.
if test "$(head -c 4 "$daemon")" = $'\177ELF' && ! grep -qa 'GHC RTS' "$daemon"; then
  echo 'SKIP: upload-work (not the Haskell daemon)'
  exit 77
fi

clear_away "$work"
mkdir -p "$work"
allocated=() # MiB
for entries in 256 512; do
  name=flat-$entries
  fixture=$work/$name
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/in/$name"
  head -c $((entries * 131072)) /dev/urandom | split -b 131072 -a 3 - "$fixture/in/$name/f"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache"

  goonix_start_capped "$root/pre-inst-env" env GHCRTS=-S "$daemon" --disable-chroot \
    --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"

  status=0
  MEMORY_BOUND_CASE=$name MEMORY_BOUND_INPUT="$fixture/in" \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/memory-bound.scm" >"$fixture/client.log" 2>&1 || status=1
  # An idle runtime collects once more, which counts what is left.
  sleep 1
  goonix_stop_capped "$pid" "$scope"
  pid=
  grep -E '^(REGISTERED|FAILED) ' "$fixture/client.log" | cut -c1-200 || true
  if test "$status" != 0; then
    echo "FAIL upload-work: the upload of $entries entries"
    tail -n 20 "$fixture/client.log"; exit 1
  fi
  count=$(awk '/\(Gen: *[0-9]+\)/ { total += $1 } END { printf "%.0f", total / 1048576 }' "$fixture/daemon.log")
  if test "$count" -eq 0; then
    echo "FAIL upload-work: the runtime of the daemon counted no work (no lines of -S)"
    tail -n 5 "$fixture/daemon.log"
    exit 1
  fi
  echo "upload of $entries entries: $count MiB allocated"
  allocated+=("$count")
  clear_away "$fixture"
done
if test $((allocated[1] * 10)) -gt $((allocated[0] * 28)); then
  echo "FAIL upload-work: twice the entries, ${allocated[1]} MiB against ${allocated[0]} MiB"
  exit 1
fi
echo "PASS upload-work: twice the entries, ${allocated[1]} MiB against ${allocated[0]} MiB"
