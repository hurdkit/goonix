#!/usr/bin/env bash
# Regression: the sandboxes which daemons that are gone have left are removed
# at start-up, however many there are, and those still in use are kept: one
# whose plan a process has on its command line, and one that a process has
# mounted.
#
# The daemon opens its socket only afterwards.  How long that takes is printed;
# no limit is put on it, which a busy machine would break.
#
# Usage: stale-sandboxes.sh [DAEMON] [NUMBER]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
if goonix_no_sandbox; then
  echo 'SKIP: stale sandbox mounts require a mount namespace'
  exit 77
fi
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")
number=${2:-3000}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-900}
fixture=$(mktemp -d /tmp/goonix-stale-XXXXXX)
builds=$fixture/var/build
pid= scope= others=()
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  for other in "${others[@]}"; do kill "$other" 2>/dev/null || true; done
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture"
  return "$status"
}
trap cleanup EXIT
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/mnt" "$builds"
mkfifo "$fixture/wait"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

# No process has a number above the largest.
gone=$(($(cat /proc/sys/kernel/pid_max) + 1))
name=goonix-sandbox-$gone-1
for i in $(seq 1 "$number"); do echo "$builds/$name-$i/root"; done | xargs mkdir -p
for i in $(seq 1 "$number"); do : >"$builds/$name-$i.plan"; done

# As the sandbox helper, which is run with the plan.
tail -f "$builds/$name-1.plan" >/dev/null 2>&1 & others+=($!)
# As a builder: only its mount namespace tells.
unshare --user --map-root-user --mount bash -c \
  'mount --bind "$1" "$2" && : >"$3" && read -r -t 1000 <>"$4"' \
  _ "$builds/$name-2/root" "$fixture/mnt" "$fixture/mounted" "$fixture/wait" & others+=($!)
for i in $(seq 1 500); do test -e "$fixture/mounted" && break; sleep .02; done
test -e "$fixture/mounted"

start=$(date +%s%N)
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --no-offload \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
until test -S "$GUIX_DAEMON_SOCKET"; do kill -0 "$pid"; sleep .01; done
processes=(/proc/[0-9]*)
echo "the socket is there after $((($(date +%s%N) - start) / 1000000)) ms," \
  "for $number sandboxes and some ${#processes[@]} processes"

failures=0
left=$(find "$builds" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
if test "$left" = "$(printf '%s\n' "$name-1" "$name-1.plan" "$name-2" "$name-2.plan")"; then
  echo "PASS the two in use are kept and the others are gone"
else
  echo "FAIL left: $(echo "$left" | head -8 | tr '\n' ' ') ($(echo "$left" | grep -c .) entries)"
  failures=1
fi
if grep -Fxq "guix-daemon: removing $((number - 2)) sandboxes which earlier daemons left in $builds" \
    "$fixture/daemon.log"; then
  echo "PASS the daemon says how many it removes"
else
  echo "FAIL no word of how many are removed:"; tail -3 "$fixture/daemon.log"
  failures=1
fi
exit "$failures"
