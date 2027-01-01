#!/usr/bin/env bash
# The files of a content-addressed output are opened by the bytes of their
# names, which need not be ASCII.  The client is ca-names.scm.
#
# Usage: ca-names.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/ca-names}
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

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$(dirname "$fixture")"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache"
cp "$root/tests/keys/openpgp/signing-key.sec" "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
chmod 400 "$fixture/etc/signing-key.sec"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/ca-names.scm" >"$fixture/client.log" 2>&1 || status=1
out=$(sed -n 's/^BUILT //p' "$fixture/client.log")
expect() { # WHAT FILE CONTENTS
  if test -f "$2" && test "$(cat "$2")" = "$3"; then
    echo "PASS $1"
  else
    echo "FAIL $1"; status=1
  fi
}
if test -n "$out"; then
  inner=$out/$'d\303\251'
  expect 'an accented name' "$out/"$'\303\251' accented
  expect 'a name which is no text' "$out/"$'\377' 'no text'
  expect 'the own path in a file below an accented name' "$inner/self" "$inner/self"
  grep '^REGISTERED ' "$fixture/client.log"
  for reference in "$(basename "$out")" "$(basename "$(cat "$out/input")")"; do
    # The references are the list at the end of the line.
    if grep '^REGISTERED ' "$fixture/client.log" | sed 's/^[^(]*(//' | grep -qF -- "$reference"; then
      echo "PASS registered as referring to $reference"
    else
      echo "FAIL $reference is not among the references"; status=1
    fi
  done
else
  echo 'FAIL the output is built'; status=1
  grep '^FAILED ' "$fixture/client.log" || tail -n 30 "$fixture/client.log"
fi
if test "$status" -ne 0; then tail -n 20 "$fixture/daemon.log" >&2; fi
exit "$status"
