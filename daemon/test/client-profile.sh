#!/usr/bin/env bash
# Regression: the daemon makes STATE/profiles/per-user/NAME for the user of its
# client, owned by that user, and for the user which a client without
# credentials names.  The clients are in client-profile.scm.
#
# Usage: client-profile.sh [DAEMON]
# Runs DAEMON (default the daemon of this tree) as root of a user namespace and
# the clients as other users of it, which needs subordinate ids.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")

if test "$(uname -s)" = GNU; then
  echo 'SKIP: client-profile (no user namespaces on GNU/Hurd)'
  exit 0
fi

if test -z "${CLIENT_PROFILE_NS:-}"; then
  uid=$(id -u) gid=$(id -g)
  subuid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subuid 2>/dev/null | head -1)
  subgid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subgid 2>/dev/null | head -1)
  if test -z "$subuid" || test -z "$subgid"; then
    echo "client profile: SKIP (no subordinate ids)"
    exit 0
  fi
  # Users, mounts, processes and a loopback interface of this script's own.
  CLIENT_PROFILE_NS=1 exec unshare --user \
    --map-users="0:$uid:1" --map-users="1:$subuid:2000" \
    --map-groups="0:$gid:1" --map-groups="1:$subgid:2000" \
    --mount --net --pid --fork --kill-child --mount-proc -- \
    bash "$0" "$daemon"
fi

. "$root/daemon/test/lib.sh"
if test "$$" != 1; then
  echo "client profile: runs in a namespace of its own only" >&2
  exit 1
fi
export GUILE_AUTO_COMPILE=0
fixture=$(mktemp -d /tmp/goonix-client-profile.XXXXXX)
chmod 755 "$fixture"
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then
    tail -20 "$fixture/daemon.log" >&2 || true
  else
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  fi
  return "$status"
}
trap cleanup EXIT

# The users.  frank's id is not one of the namespace, so nothing can be given to
# that user; 1003 has no entry.
{
  echo 'root:x:0:0::/tmp:/bin/sh'
  for user in alice:1000 bob:1001 carol:1002 eve:1004 frank:60000; do
    echo "${user%:*}:x:${user#*:}:${user#*:}::/var/empty:/bin/sh"
  done
} >"$fixture/passwd"
printf 'root:x:0:\n' >"$fixture/group"
printf 'passwd: files\ngroup: files\nhosts: files\n' >"$fixture/nsswitch.conf"
mount --bind "$fixture/passwd" /etc/passwd
mount --bind "$fixture/group" /etc/group
mount --bind "$fixture/nsswitch.conf" /etc/nsswitch.conf
if test -d /var/run/nscd; then mount -t tmpfs none /var/run/nscd; fi

"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture/s"
mkdir -p "$fixture/s/etc" "$fixture/s/cache"
chmod 755 "$fixture/s" "$fixture/s/var"
export NIX_STORE_DIR="$fixture/s/store" GUIX_DATABASE_DIRECTORY="$fixture/s/db"
export GUIX_STATE_DIRECTORY="$fixture/s/var" GUIX_DAEMON_SOCKET="$fixture/s/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/s/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/s/etc"
export XDG_CACHE_HOME="$fixture/s/cache"
"$root/pre-inst-env" guile --no-auto-compile \
  -c '(use-modules (guix build syscalls)) (set-network-interface-up "lo")'
tcp=127.0.0.1:44146
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" --listen="$tcp" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
check() { # label expected found
  if test "$2" = "$3"; then
    echo "PASS $1"
  else
    echo "FAIL $1: expected $2, found $3"
    status=1
  fi
}
client() { # uid where [USER]
  GOONIX_TEST_TIMEOUT=120 goonix_run_capped env USER="${3:-unnamed}" \
    "$root/pre-inst-env" guile --no-auto-compile "$here/client-profile.scm" \
    "$1" "$2" >"$fixture/client.log" 2>&1 && echo served || echo refused
}
per=$fixture/s/var/profiles/per-user
directory() { stat -c '%u %a' "$per/$1" 2>/dev/null || echo none; }
entries() { ls "$per" | tr '\n' ' '; }

check "a client is served" served "$(client 1000 "$GUIX_DAEMON_SOCKET")"
check "its user has a profile directory" "1000 755" "$(directory alice)"

mkdir -m 700 "$per/bob"
client 1001 "$GUIX_DAEMON_SOCKET" >/dev/null
check "a directory which is there stays as it is" "0 700" "$(directory bob)"

before=$(entries)
check "a user without an entry is served" served "$(client 1003 "$GUIX_DAEMON_SOCKET")"
check "and gets no directory" "$before" "$(entries)"
check "and is told" 1 "$(grep -c 'user with UID 1003 not found' "$fixture/client.log")"

check "a client over TCP is served" served "$(client 1002 "guix://$tcp")"
check "the user it names has a profile directory" "1002 755" "$(directory carol)"

before=$(entries)
check "a name without an entry is accepted" served "$(client 1003 "guix://$tcp" nobody-here)"
check "and gets no directory" "$before" "$(entries)"

check "a user nothing can be given to is accepted" served "$(client 1003 "guix://$tcp" frank)"
check "and no directory is left" none "$(directory frank)"

: >"$per/eve"
check "a file in the directory's place refuses the client" refused \
  "$(client 1004 "$GUIX_DAEMON_SOCKET")"
check "which is told why" 1 "$(grep -c "is not a directory" "$fixture/client.log")"

# A name service which fails: a socket where the password file was cannot be
# opened, and that is not the report of a missing entry.  Its users are served
# as those without one.
mount --bind "$GUIX_DAEMON_SOCKET" /etc/passwd
check "a user which cannot be looked up is served" served \
  "$(client 1000 "$GUIX_DAEMON_SOCKET")"
check "and is told" 1 "$(grep -c 'user with UID 1000 not found' "$fixture/client.log")"
check "a name which cannot be looked up is accepted" served \
  "$(client 1003 "guix://$tcp" carol)"
umount /etc/passwd

exit "$status"
