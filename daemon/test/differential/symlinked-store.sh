#!/usr/bin/env bash
# Regression: a store which is a symbolic link, or is below one, is refused, as
# C++ checkStoreNotSymlink (nix/libstore/local-store.cc) does.  A client names
# such a store by where the link leads and the daemon does not, so that builds
# fail for an incorrect output.  NIX_IGNORE_SYMLINK_STORE=1 lifts it.
#
# C++ refuses each connection; the Haskell daemon ends at start-up.  Either way
# that is the message and no client is served.
#
# Usage: symlinked-store.sh [DAEMON]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}")
base=$(cd "$(mktemp -d /tmp/goonix-symlink-XXXXXX)" && pwd -P)
pid= scope=
stop() {
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope" || true; pid=; fi
}
cleanup() {
  status=$?
  trap - EXIT
  stop
  chmod -R u+rwX "$base" 2>/dev/null || true
  rm -rf "$base"
  return "$status"
}
trap cleanup EXIT

export GUIX_DATABASE_DIRECTORY="$base/real/db" GUIX_STATE_DIRECTORY="$base/real/var"
export GUIX_DAEMON_SOCKET="$base/real/var/socket" GUIX_LOG_DIRECTORY="$base/real/var/log/guix"
export GUIX_CONFIGURATION_DIRECTORY="$base/real/etc" XDG_CACHE_HOME="$base/real/cache"
export GUILE_AUTO_COMPILE=0

# Start a daemon on the store named STORE, with NIX_IGNORE_SYMLINK_STORE set to
# IGNORE, and ask it to add a file.  What both said is left in $said.
ask() { # store ignore
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$base/real"
  mkdir -p "$base/real/etc" "$base/real/cache"
  export NIX_STORE_DIR=$1
  goonix_start_capped "$root/pre-inst-env" env NIX_IGNORE_SYMLINK_STORE="$2" "$daemon" \
    --disable-chroot --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
    >"$base/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1000); do
    test -S "$GUIX_DAEMON_SOCKET" && break
    kill -0 "$pid" 2>/dev/null || break
    sleep .01
  done
  : >"$base/client.log"
  if test -S "$GUIX_DAEMON_SOCKET"; then
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile -c '
(use-modules (guix store) (srfi srfi-34))
(guard (c (#t (format #t "refused: ~a~%"
                      (if (store-protocol-error? c)
                          (store-protocol-error-message c)
                          c))))
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (format #t "served: ~a~%" (add-text-to-store store "symlinked" "text"))))' \
      >"$base/client.log" 2>&1 || true
  fi
  stop
  said=$(cat "$base/daemon.log" "$base/client.log")
}

failures=0
refused() { # case store link
  local message="the path \`$3' is a symlink; this is not allowed for the store and its parent directories"
  ask "$2" ""
  if grep -Fq "$message" <<<"$said" && ! grep -q '^served: ' <<<"$said"; then
    echo "PASS $1"
  else
    echo "FAIL $1"; printf '%s\n' "$said" | tail -8; failures=$((failures + 1))
  fi
}

ln -s real "$base/link"
ln -s real/store "$base/store-link"
refused "a link above the store" "$base/link/store" "$base/link"
refused "a store which is a link" "$base/store-link" "$base/store-link"
# With the variable the same store is served.
ask "$base/link/store" 1
if grep -q '^served: ' <<<"$said"; then
  echo "PASS NIX_IGNORE_SYMLINK_STORE=1"
else
  echo "FAIL NIX_IGNORE_SYMLINK_STORE=1"; printf '%s\n' "$said" | tail -8; failures=$((failures + 1))
fi
test "$failures" = 0 && echo "symlinked store: PASS"
