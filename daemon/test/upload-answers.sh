#!/usr/bin/env bash
# While one client uploads a large file, another which asks for something
# trivial every 10 ms is answered: no call of the daemon's keeps a capability,
# and with it every collection, for as long as the upload is large.  Once with
# the daemon's own runtime options, and once with one capability, as on a
# machine with one processor.  The upload is UPLOAD_MIB MiB; an answer may take
# ANSWER_BOUND_MS at most.  A time grows with whatever else the machine does, so
# a case fails only if it is over that in two runs one after the other.  The
# clients are upload-answers.scm and memory-bound.scm, which uploads.
#
# Usage: upload-answers.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
work=${2:-$root/.scratch/upload-answers}
size=${UPLOAD_MIB:-512}
bound=${ANSWER_BOUND_MS:-100}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

# A guest there takes longer over everything than the bound allows: times are
# held to there only when a bound is given.
if test "$(uname -s)" = GNU && test -z "${ANSWER_BOUND_MS-}"; then
  echo 'SKIP: upload-answers (times are not to be held to on GNU/Hurd)'
  exit 77
fi

pid= scope= asker=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$asker"; then kill "$asker" 2>/dev/null || true; fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

clear_away() { # DIRECTORY
  if test -e "$1"; then chmod -R u+rwX "$1" 2>/dev/null || true; rm -rf "$1"; fi
}

clear_away "$work"
mkdir -p "$work"

# One upload with a client asking beside it, the daemon's runtime given OPTIONS.
# Sets longest to the longest answer in ms, or to nothing if it did not run.
longest=
upload() { # OPTIONS
  fixture=$work/run$1
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/in"
  head -c $((size * 1048576)) /dev/zero >"$fixture/in/upload-answers"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache"

  goonix_start_capped "$root/pre-inst-env" env GHCRTS="$1" "$daemon" --disable-chroot \
    --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"

  STOP_FILE="$fixture/stop" READY_FILE="$fixture/ready" \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/upload-answers.scm" >"$fixture/asker.log" 2>&1 &
  asker=$!
  for i in $(seq 1 1200); do test -e "$fixture/ready" && break; kill -0 "$asker"; sleep .05; done
  test -e "$fixture/ready"
  uploaded=1
  MEMORY_BOUND_CASE=upload-answers MEMORY_BOUND_INPUT="$fixture/in" \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/memory-bound.scm" >"$fixture/client.log" 2>&1 || uploaded=0
  touch "$fixture/stop"
  wait "$asker" || uploaded=0
  asker=
  goonix_stop_capped "$pid" "$scope"
  pid=

  longest=$(sed -n 's/^ANSWERS .* LONGEST_MS //p' "$fixture/asker.log")
  if test "$uploaded" = 0 || test -z "$longest"; then
    longest=
    tail -n 20 "$fixture/client.log" "$fixture/asker.log"
  fi
  grep '^ANSWERS ' "$fixture/asker.log" || true
  clear_away "$fixture"
}

status=0
for options in '' -N1; do
  what="upload of $size MiB${options:+ with $options}"
  for run in first second; do
    upload "$options"
    if test -z "$longest"; then
      echo "FAIL $what: it did not run"; status=1; break
    elif test "$longest" -le "$bound"; then
      echo "PASS $what: the longest answer took $longest ms"; break
    elif test "$run" = first; then
      echo "$what: an answer took $longest ms, more than $bound; once more"
    else
      echo "FAIL $what: an answer took $longest ms, more than $bound, in two runs"; status=1
    fi
  done
done
exit "$status"
