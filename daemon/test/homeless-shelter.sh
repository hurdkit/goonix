#!/usr/bin/env bash
# Regression: a build without chroot does not start while /homeless-shelter,
# the HOME that builders are given, exists.  It is made in a root of this
# script's own.  The client is in homeless-shelter.scm.
#
# Usage: homeless-shelter.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).  FIXTURE must not exist.
#
# The machine's own directories are mounted below a directory in /tmp here.
# Nothing in this script may remove anything recursively: that directory is
# removed with rmdir, outside the namespace which held the mounts.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")

# Outside: nothing is mounted yet, so the fixture is made here; then a user
# and mount namespace.
if test -z "${HOMELESS_SHELTER_INSIDE:-}"; then
  if ! unshare --user --map-root-user --mount true 2>/dev/null; then
    echo "homeless shelter: SKIP (no user namespace)"
    exit 0
  fi
  if test -n "${2:-}"; then
    fixture=$(readlink -m "$2")
    if test -e "$fixture"; then
      echo "homeless shelter: $fixture exists" >&2
      exit 1
    fi
  else
    mkdir -p "$root/.scratch"
    fixture=$(mktemp -d "$root/.scratch/homeless.XXXXXX")/f
  fi
  mkdir -p "$(dirname "$fixture")"
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache"
  new=$(mktemp -d /tmp/goonix-homeless.XXXXXX)
  status=0
  HOMELESS_SHELTER_INSIDE=1 unshare --user --map-root-user --mount \
    bash "$root/daemon/test/homeless-shelter.sh" "$daemon" "$fixture" "$new" || status=$?
  # rmdir and nothing else: see above.
  rmdir "$new"
  exit "$status"
fi
fixture=$2
# In the namespace: a root with the directories of this one and
# /homeless-shelter.  Its mounts go when the namespace does.
if test "$HOMELESS_SHELTER_INSIDE" = 1; then
  new=$3
  mount -t tmpfs tmpfs "$new"
  for entry in /*; do
    name=${entry#/}
    if test -L "$entry"; then
      ln -s "$(readlink "$entry")" "$new/$name"
    elif test -d "$entry" && test "$name" != homeless-shelter; then
      mkdir "$new/$name"
      mount --rbind "$entry" "$new/$name"
    fi
  done
  mkdir "$new/homeless-shelter"
  HOMELESS_SHELTER_INSIDE=2 exec chroot "$new" "$(command -v bash)" \
    "$root/daemon/test/homeless-shelter.sh" "$daemon" "$fixture"
fi

cd "$root"
test -d /homeless-shelter
. "$root/daemon/test/lib.sh"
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
  "$root/daemon/test/homeless-shelter.scm" >"$fixture/client.log" 2>&1 || status=1
grep -E '^(PASS|FAIL) ' "$fixture/client.log" || { status=1; tail -30 "$fixture/client.log"; }
if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
exit "$status"
