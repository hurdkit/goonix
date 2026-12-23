#!/usr/bin/env bash
# Regression: what a build leaves in the store and in STATE/build, and what of
# it others can reach.  Each case is in build-outputs.scm; after each one
# STATE/build holds nothing of a build.
#
# Usage: build-outputs.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree) without build users
# and, where this user has subordinate ids, as root of a user namespace with
# build users; with and without the sandbox each time.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")

if test -z "${BUILD_OUTPUTS_USERS:-}"; then
  status=0
  BUILD_OUTPUTS_USERS=none bash "$0" "$daemon" "${2:-}" || status=1
  uid=$(id -u) gid=$(id -g)
  subuid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subuid 2>/dev/null | head -1)
  subgid=$(sed -n "s/^$(id -un):\([0-9]*\):.*/\1/p" /etc/subgid 2>/dev/null | head -1)
  if test -n "$subuid" && test -n "$subgid"; then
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
if test "$users" = pool; then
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
  # What a fixed-output derivation has to make, and a fifo to wait on.
  mkdir -p "$dir/fixed"; echo full >"$dir/fixed/full"
  mkfifo "$dir/tick"
  chmod 666 "$dir/tick"
}

if test "$users" != pool; then
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixture"
fi
make_inputs

failed=0
cases=${BUILD_OUTPUTS_CASES:-deep directory import leftover holding apart}
for mode in direct sandbox; do
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture/s"
  mkdir -p "$fixture/s/etc" "$fixture/s/cache"
  export NIX_STORE_DIR="$fixture/s/store" GUIX_DATABASE_DIRECTORY="$fixture/s/db"
  export GUIX_STATE_DIRECTORY="$fixture/s/var" GUIX_DAEMON_SOCKET="$fixture/s/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/s/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/s/etc"
  export XDG_CACHE_HOME="$fixture/s/cache" GUILE_AUTO_COMPILE=0
  options=()
  if test "$mode" = direct; then options+=(--disable-chroot); fi
  if test "$users" = pool; then
    printf 'root:x:0:0::/tmp:/bin/sh\n' >"$fixture/passwd"
    printf 'root:x:0:\nguixbuild:x:30:builder1,builder2,builder3\n' >"$fixture/group"
    for n in 1 2 3; do
      printf 'builder%s:x:%s:30::/var/empty:/bin/sh\n' "$n" "$n" >>"$fixture/passwd"
    done
    mount --bind "$fixture/passwd" /etc/passwd
    mount --bind "$fixture/group" /etc/group
    chgrp guixbuild "$fixture/s/store"
    chmod 1775 "$fixture/s/store"
    options+=(--build-users-group=guixbuild)
  fi
  GOONIX_TEST_TIMEOUT=1200 goonix_start_capped "$root/pre-inst-env" "$daemon" \
    --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" "${options[@]}" \
    >>"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 600); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
  for case in $cases; do
    label="build outputs, $case, $mode, users $users"
    # This changes what a builder does while it runs, which the sandbox hides.
    case $mode:$case in
    sandbox:import) echo "$label: SKIP (the sandbox hides the signal)"; continue ;;
    esac
    # What becomes of a kept directory takes a client other than root.
    if test "$users:$case" = none:directory && test "$(id -u)" = 0; then
      echo "$label: SKIP (run as root)"
      continue
    fi
    GOONIX_TEST_TIMEOUT=${BUILD_OUTPUTS_CASE_TIMEOUT:-300} \
      goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
      "$here/build-outputs.scm" "$case" "$fixture/inputs" "$users" "$mode" \
      >"$fixture/client.log" 2>&1 || true
    left=
    for entry in "$GUIX_STATE_DIRECTORY"/build/goonix-*; do
      test -e "$entry" || test -L "$entry" || continue
      left="$left ${entry##*/}"
    done
    if grep -Fqx "$case: pass" "$fixture/client.log" && test -z "$left"
    then echo "$label: PASS"
    else
      echo "$label: FAIL${left:+ (left in STATE/build:$left)}"
      tail -15 "$fixture/client.log"; failed=1
    fi
  done
  goonix_stop_capped "$pid" "$scope"
  pid=
done
test "$failed" = 0
