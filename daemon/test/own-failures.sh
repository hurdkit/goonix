#!/usr/bin/env bash
# Regression: with --cache-failures only an output which a check refused is
# remembered.  A build whose output the daemon could not take, because the
# database refused it or because there was no room for the copy, runs again
# once it can.  A trigger stands for a database which cannot; a limit on the
# size of a file, which the builder lifts for itself, for a full disk.  The
# client is in own-failures.scm.
#
# Usage: own-failures.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/own-failures}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0

pid= scope= private=
stop_daemon() {
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  pid= scope=
}
cleanup() {
  status=$?
  trap - EXIT
  stop_daemon
  if [[ -n $private ]]; then settrans -fga "$private" || status=1; fi
  exit "$status"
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

# start_daemon [BLOCKS]: with a limit of BLOCKS KiB on the size of a file.
start_daemon() {
  rm -f "$GUIX_DAEMON_SOCKET"
  goonix_start_capped bash -c 'if test -n "$1"; then trap "" XFSZ; ulimit -S -f "$1"; fi; shift; exec "$@"' \
    bash "${1:-}" "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
    --no-offload --cache-failures --listen="$GUIX_DAEMON_SOCKET" >>"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
}

status=0
client() {
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/own-failures.scm" "$1" >"$fixture/client-$1.log" 2>&1 || status=1
  grep -E '^(PASS|FAIL) |^  ' "$fixture/client-$1.log" ||
    { status=1; tail -30 "$fixture/client-$1.log"; }
  if grep -q '^FAIL ' "$fixture/client-$1.log"; then status=1; fi
}
sql() {
  sqlite3 -cmd ".timeout 20000" "$fixture/db/db.sqlite" "$1"
}
start_daemon
sql "create trigger refuse before insert on ValidPaths
  when new.path like '%-refused' begin select raise(abort, 'refused by the test'); end;"
client refused
sql "drop trigger refuse;"
client again
# What a check does refuse is still remembered.
client forbidden
client forbidden-again
stop_daemon
if [[ $(uname -s) == GNU ]]; then
  # The file size limit does not survive exec here. Leave room for the
  # builder's 8 MiB file, but not for the daemon's copy alongside it.
  # Use a fresh database for the private store and keep it across retries.
  mkdir "$fixture/disk" "$fixture/large-db"
  sqlite3 "$fixture/large-db/db.sqlite" < "$root/guix/store/schema.sql"
  printf 7 > "$fixture/large-db/schema"
  image=$fixture/store.ext2
  if [[ -n ${GOONIX_TEST_EXT2_IMAGE:-} ]]; then
    cp "$GOONIX_TEST_EXT2_IMAGE" "$image"
  else
    mke2fs -q -t ext2 -m 0 -E "root_owner=$(id -u):$(id -g)" "$image" 32M
  fi
  settrans -ac "$fixture/disk" /hurd/ext2fs "$image" </dev/null >/dev/null
  private=$fixture/disk
  export NIX_STORE_DIR="$private/store" GUIX_DATABASE_DIRECTORY="$fixture/large-db"
  mkdir "$NIX_STORE_DIR"
  dd if=/dev/zero of="$private/reserve" bs=1M count=17
  start_daemon
else
  start_daemon 4096
fi
client large
stop_daemon
if [[ -n $private ]]; then : > "$private/reserve"; fi
start_daemon
client large-again
if test "$status" -ne 0; then tail -20 "$fixture/daemon.log" >&2; fi
exit "$status"
