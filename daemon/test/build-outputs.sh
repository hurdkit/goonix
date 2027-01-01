#!/usr/bin/env bash
# Regression: what a build leaves in the store and in STATE/build, and what of
# it others can reach.  Each case is in build-outputs.scm; after each one
# STATE/build holds nothing of a build.
#
# Usage: build-outputs.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree) without build users
# and, where this user has subordinate ids, as root of a user namespace with
# build users; with and without the sandbox each time.  With
# BUILD_OUTPUTS_REAL_ROOT=1, as root on a machine made for this test, the
# second half is run as root of the system itself.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")

if test -z "${BUILD_OUTPUTS_USERS:-}"; then
  status=0
  BUILD_OUTPUTS_USERS=none bash "$0" "$daemon" "${2:-}" || status=1
  if test "$(uname -s)" = GNU; then
    echo "build outputs, with build users: SKIP (no private PID and mount namespaces on the Hurd)"
    exit "$status"
  fi
  uid=$(id -u) gid=$(id -g)
  subuid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subuid 2>/dev/null | head -1)
  subgid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subgid 2>/dev/null | head -1)
  if test "${BUILD_OUTPUTS_REAL_ROOT:-}" = 1; then
    BUILD_OUTPUTS_OUTER_MNT=$(readlink /proc/self/ns/mnt) BUILD_OUTPUTS_USERS=pool \
      unshare --mount --pid --fork --kill-child --mount-proc -- \
      bash "$0" "$daemon" "${2:-}" || status=1
  elif test -n "$subuid" && test -n "$subgid"; then
    BUILD_OUTPUTS_USERS=pool unshare --user \
      --map-users="0:$uid:1" --map-users="1:$subuid:64" \
      --map-groups="0:$gid:1" --map-groups="1:$subgid:64" \
      --mount --pid --fork --kill-child --mount-proc -- \
      bash "$0" "$daemon" "${2:-}" || status=1
  else
    echo "build outputs, with build users: SKIP (no subordinate ids)"
  fi
  exit "$status"
fi

. "$root/daemon/test/lib.sh"
users=$BUILD_OUTPUTS_USERS
# The daemon ends the processes of its build users, so those here are only the
# namespace's: a process namespace and a user namespace of this script's own,
# and a group that the system does not have.
group=goonix-test-build
if test "$users" = pool; then
  # Never the system's own processes and mounts: a process namespace of this
  # script's own, and a user namespace or, as real root, a mount namespace.
  apart=
  if test "${BUILD_OUTPUTS_REAL_ROOT:-}" = 1; then
    test -n "${BUILD_OUTPUTS_OUTER_MNT:-}" &&
      test "$(readlink /proc/self/ns/mnt)" != "$BUILD_OUTPUTS_OUTER_MNT" && apart=yes
  else
    grep -qx ' *0 *0 *4294967295' /proc/self/uid_map || apart=yes
  fi
  if test "$$" != 1 || test "$apart" != yes; then
    echo "build outputs: build users are taken in a namespace of this script's own only" >&2
    exit 1
  fi
  # The build users have to reach the store.
  fixture=$(mktemp -d /tmp/goonix-build-outputs.XXXXXX)
  chmod 755 "$fixture"
else
  fixture=${2:-$root/.scratch/build-outputs}
fi
pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test "$status" -ne 0; then tail -40 "$fixture/daemon.log" >&2 || true
  elif test "$users" = pool; then
    chmod -R u+rwX "$fixture" 2>/dev/null || true
    rm -rf "$fixture"
  fi
  return "$status"
}
trap cleanup EXIT

# Inputs with what the bootstrap shell cannot make.
make_inputs() {
  local dir=$fixture/inputs
  # A tree with a read-only directory, a hard link and a link out of it.
  mkdir -p "$dir/tree/ro" "$dir/sentinel"
  printf keep >"$dir/sentinel/file"
  chmod 777 "$dir/sentinel"; chmod 666 "$dir/sentinel/file"
  printf x >"$dir/tree/ro/f"; ln "$dir/tree/ro/f" "$dir/tree/ro/g"
  ln -s "$dir/sentinel" "$dir/tree/ro/outside"
  chmod 555 "$dir/tree/ro"
  tar -C "$dir/tree" -cf "$dir/tree.tar" ro
  # Files with bits that a kept build directory does not have.
  mkdir -p "$dir/bits"
  printf s >"$dir/bits/s"; chmod 4755 "$dir/bits/s"
  printf w >"$dir/bits/w"; chmod 666 "$dir/bits/w"
  tar -C "$dir/bits" -cf "$dir/bits.tar" s w
  # A named pipe, modes, a file with two names, and a link for an output.
  mkdir -p "$dir/pipe" "$dir/modes/dir" "$dir/links" "$dir/link"
  mkfifo "$dir/pipe/pipe"
  tar -C "$dir/pipe" -cf "$dir/pipe.tar" pipe
  printf p >"$dir/modes/private"; chmod 600 "$dir/modes/private"
  printf x >"$dir/modes/program"; chmod 700 "$dir/modes/program"
  printf y >"$dir/modes/dir/inner"; chmod 700 "$dir/modes/dir"
  tar -C "$dir/modes" -cf "$dir/modes.tar" private program dir
  # A file that can only be run, under two names.
  printf z >"$dir/modes/run"; ln "$dir/modes/run" "$dir/modes/run2"
  tar -C "$dir/modes" --mode=0111 -rf "$dir/modes.tar" run run2
  # A file that is mostly a hole.
  mkdir -p "$dir/sparse"
  truncate -s 16M "$dir/sparse/file"; printf end >>"$dir/sparse/file"
  tar -C "$dir/sparse" --sparse -cf "$dir/sparse.tar" file
  printf a >"$dir/links/a"; ln "$dir/links/a" "$dir/links/b"; ln -s a "$dir/links/c"
  tar -C "$dir/links" -cf "$dir/links.tar" a b c
  ln -s TARGET "$dir/link/link"
  tar -C "$dir/link" -cf "$dir/link.tar" link
  # What a fixed-output derivation has to make, and a fifo to wait on.
  mkdir -p "$dir/fixed"; echo full >"$dir/fixed/full"
  mkfifo "$dir/tick"
  chmod 666 "$dir/tick"
  # Where a builder that is another user can leave a note.
  mkdir -m 1777 "$dir/signals"
}

if test "$users" != pool; then
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixture"
fi
make_inputs

start_daemon() {
  rm -f "$GUIX_DAEMON_SOCKET"
  GOONIX_TEST_TIMEOUT=1200 goonix_start_capped "$root/pre-inst-env" "$daemon" \
    --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" "${options[@]}" \
    >>"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
}

# The daemon's own process, below what started it.  Only for a process
# namespace of this script's own, where no other daemon can be found.
daemon_pid() {
  local exe entry
  exe=$(readlink -f "$daemon")
  for entry in /proc/[0-9]*; do
    if test "$(readlink "$entry/exe" 2>/dev/null)" = "$exe"; then
      echo "${entry#/proc/}"
      return 0
    fi
  done
  return 1
}

client() { # case phase
  GOONIX_TEST_TIMEOUT=${BUILD_OUTPUTS_CASE_TIMEOUT:-300} \
    goonix_run_capped env BUILD_OUTPUTS_PHASE="$2" "$root/pre-inst-env" guile --no-auto-compile \
    "$here/build-outputs.scm" "$1" "$fixture/inputs" "$users" "$mode" \
    >"$fixture/client.log" 2>&1
}

# The build users, once for both modes.  A second mount on the same name would
# sit on the file mounted before, which could then not be removed.
if test "$users" = pool; then
  printf 'root:x:0:0::/tmp:/bin/sh\n' >"$fixture/passwd"
  printf 'root:x:0:\n%s:x:30:builder1,builder2,builder3\n' "$group" >"$fixture/group"
  for n in 1 2 3; do
    printf 'builder%s:x:%s:30::/var/empty:/bin/sh\n' "$n" "$n" >>"$fixture/passwd"
  done
  mount --bind "$fixture/passwd" /etc/passwd
  mount --bind "$fixture/group" /etc/group
fi

failed=0
cases=${BUILD_OUTPUTS_CASES:-deep directory import collected leftover holding apart stranger chattering stopped-client pipe modes sparse links sibling-link new-files failed timeout killed killed-waiting restarted checked valid ca-check}
for mode in direct sandbox; do
  if test "$mode" = sandbox && test "$(uname -s)" = GNU; then
    echo "build outputs, sandbox: SKIP (the Hurd daemon always runs builders directly)"
    continue
  fi
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture/s"
  mkdir -p "$fixture/s/etc" "$fixture/s/cache"
  # The daemon signs the record of a content-addressed build.
  cp "$root/tests/keys/openpgp/signing-key.sec" \
    "$root/tests/keys/openpgp/signing-key.pub" "$fixture/s/etc/"
  chmod 400 "$fixture/s/etc/signing-key.sec"
  export NIX_STORE_DIR="$fixture/s/store" GUIX_DATABASE_DIRECTORY="$fixture/s/db"
  export GUIX_STATE_DIRECTORY="$fixture/s/var" GUIX_DAEMON_SOCKET="$fixture/s/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/s/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/s/etc"
  export XDG_CACHE_HOME="$fixture/s/cache" GUILE_AUTO_COMPILE=0
  options=()
  if test "$mode" = direct; then options+=(--disable-chroot); fi
  if test "$users" = pool; then
    chgrp "$group" "$fixture/s/store"
    chmod 1775 "$fixture/s/store"
    options+=(--build-users-group="$group")
  fi
  start_daemon
  for case in $cases; do
    label="build outputs, $case, $mode, users $users"
    case $case in
      stranger|chattering|stopped-client)
        if test "$(uname -s)" = GNU; then
          echo "$label: SKIP (cannot reopen a builder's log through /proc/PID/fd/1 on the Hurd)"
          continue
        fi ;;
    esac
    # This changes what a builder does while it runs, which the sandbox hides.
    case $mode:$case in
    sandbox:import | sandbox:new-files | sandbox:killed | sandbox:killed-waiting \
    | sandbox:restarted | sandbox:checked | sandbox:valid | sandbox:stopped-client)
      echo "$label: SKIP (the sandbox hides the signal)"; continue ;;
    # A minute each time, and the sandbox does not change it.
    sandbox:chattering) echo "$label: SKIP (shown without the sandbox)"; continue ;;
    esac
    # What becomes of a kept directory takes a client other than root.
    if test "$users:$case" = none:directory && test "$(id -u)" = 0; then
      echo "$label: SKIP (run as root)"
      continue
    fi
    if test "$users:$case" = none:restarted; then
      echo "$label: SKIP (nothing ends a builder without build users)"
      continue
    fi
    old= old_scope=
    if test "$case" = restarted; then
      # A daemon that has given out no user yet; it is killed while the builder
      # runs, which leaves that builder and its build directory.
      goonix_stop_capped "$pid" "$scope"
      start_daemon
      rm -rf "$fixture/inputs/restart"
      mkdir -m 1777 "$fixture/inputs/restart"
      client "$case" before &
      waiting=$!
      for i in $(seq 1 1200); do
        test -e "$fixture/inputs/restart/first" && break
        sleep .1
      done
      victim=$(daemon_pid)
      kill -KILL "$victim"
      wait "$waiting" || true
      old=$pid old_scope=$scope
      rm -rf "${GUIX_STATE_DIRECTORY:?}"/build/goonix-*
      start_daemon
    fi
    client_status=0
    client "$case" after || client_status=$?
    if test -n "$old"; then goonix_stop_capped "$old" "$old_scope"; fi
    left=
    for entry in "$GUIX_STATE_DIRECTORY"/build/goonix-*; do
      test -e "$entry" || test -L "$entry" || continue
      left="$left ${entry##*/}"
    done
    if grep -Fqx "$case: pass" "$fixture/client.log" && test -z "$left"
    then echo "$label: PASS"
    elif test "$case:$client_status" = collected:77 && test -z "$left" &&
         grep -q '^collected: SKIP (requires WAL,' "$fixture/client.log"
    then
      printf '%s: ' "$label"
      grep '^collected: SKIP (requires WAL,' "$fixture/client.log"
    else
      echo "$label: FAIL${left:+ (left in STATE/build:$left)}"
      tail -15 "$fixture/client.log"; failed=1
    fi
  done
  goonix_stop_capped "$pid" "$scope"
  pid=
done
test "$failed" = 0
