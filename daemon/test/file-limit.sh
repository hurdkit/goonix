#!/usr/bin/env bash
# One daemon process serves every client, so it raises its own limit on open
# files to the hard one.  What a build runs still sees the limit the daemon was
# started with, as under C++: a builder, and the program of a builtin one.  The
# client is in file-limit.scm.
#
# Usage: file-limit.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/file-limit}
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
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

# The program of the builtin builder: it writes the limit it finds where the
# download would go.
printf '#!/bin/sh\ntest "$1" = perform-download && ulimit -S -n >"$3"\n' >"$fixture/guix-limit"
chmod +x "$fixture/guix-limit"

# The limit on open files the daemon is started with; a build and the program
# of a builtin get it back.  What a program finds after it is executed with it
# depends on its C library: one which hands limits through exec gives it that
# limit, as on Linux, and one which does not gives it 1024, as the Hurd did
# before its library changed.  The client probes both programs it looks at.
limit=768
# No sandbox on a system which cannot give one.
sandbox=
if goonix_no_sandbox; then sandbox=--disable-chroot; fi
export FILE_LIMIT="$limit"

# pre-inst-env sets GUIX itself, so it is set again behind it.
goonix_start_capped "$root/pre-inst-env" env GUIX="$fixture/guix-limit" bash -c \
  'ulimit -S -n "$0" && echo $$ >"$1" && shift && exec "$@"' \
  "$limit" "$fixture/daemon.pid" "$daemon" $sandbox --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/file-limit.scm" >"$fixture/client.log" 2>&1 || status=1
grep -E '^(PASS|FAIL) |^  ' "$fixture/client.log" || { status=1; tail -30 "$fixture/client.log"; }
if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
# The daemon's own, where the system shows it.
limits=/proc/$(cat "$fixture/daemon.pid")/limits
if test -r "$limits"; then
  read -r soft hard <<<"$(awk '/^Max open files/ { print $4, $5 }' "$limits")"
  wanted=$hard
  if test "$hard" = unlimited || test "$hard" -gt 65536; then wanted=65536; fi
  if test "$soft" = "$wanted"; then
    echo "PASS the daemon's own limit is raised to $soft"
  else
    echo "FAIL the daemon's own limit is $soft, not $wanted"; status=1
  fi
fi
if test "$status" -ne 0; then tail -20 "$fixture/daemon.log" >&2; fi
exit "$status"
