#!/usr/bin/env bash
# Regression: a verification of the store with repair (`guix gc
# --verify=repair') does not deadlock the daemon when another client connects
# while it holds the GC lock, and a daemon told to stop meanwhile ends.
#
# C++ LocalStore::verifyStore (nix/libstore/local-store.cc) holds the GC lock
# exclusively while it checks that every valid path exists and repairs the
# missing ones; a client process that adds a temporary root meanwhile waits
# for the lock in its own process and goes on when the verification lets go
# of it.  The Haskell daemon took the same lock without the own-collector
# flag of withCollectorGCLock.  A connection that came meanwhile took the
# process-wide temporary-roots mutex and waited, holding it, for the shared
# GC lock (withTempRootFile); the repair then waited for that mutex
# (appendTempRoot), and every client of the daemon with it.  The client of
# the verification going away released nothing, and a daemon told to stop
# waited for those clients until it was killed.  Seen on a host: `guix gc
# --verify=repair' with two other clients connected hung the daemon.
#
# Each case runs with a daemon, a substitute server and a store of its own,
# and removes a valid path from disk:
#   alone       the path has a valid referrer, and the verification with
#               repair has the daemon to itself: the path is back, and the
#               client was told that it had disappeared;
#   rebuilt     the same without a substitute: the repair builds the path's
#               deriver again;
#   unreferred  the path has no valid referrer: it is no longer valid after
#               the verification, which reports no errors and tells the
#               client that the path disappeared (C++ verifyPath).
# In the other cases the path has a valid referrer, and the server holds the
# narinfo of the missing path, so that the verification waits with the GC
# lock taken; then:
#   idle        a client connected before, with a temporary root, stays idle;
#   concurrent  a client connects and adds a temporary root;
#   collector   a client asks for the dead paths, which takes the GC lock: it
#               waits for the verification, which goes on;
#   sigterm     the same, and the daemon's process is sent SIGTERM, as a
#               service manager stops it.  The Haskell daemon drains its
#               connections; the C++ one ends at once and leaves its
#               connections' processes to finish.  Either way the
#               verification and the late client are served, and the daemon
#               ends once its clients are done.
# Then the narinfo is served: the verification must end, the path must be
# back with its hash, the clients served.  In the sigterm case the daemon
# may have closed the client's connections by then (the Haskell one does,
# measured); the hash check then reads the store registry instead, see
# verify-repair-lock.scm's header.
#
# Usage: verify-repair-lock.sh [DAEMON] [WORK]
# Runs against DAEMON (default the daemon of this tree), without a chroot;
# both daemons must pass it.  VERIFY_REPAIR_LOCK_DAEMON_FLAGS replaces
# --disable-chroot, for a run as root of a user namespace with build users.
# The client is the daemon's own user, which both trust for repairs.
# root-ci-verify-repair-lock.sh runs the cases as root-ci runs the daemon.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
goonix_peer_credentials
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
work=${2:-$root/.scratch/verify-repair-lock}
client=$root/daemon/test/differential/verify-repair-lock.scm
cases=${VERIFY_REPAIR_LOCK_CASES:-alone rebuilt unreferred idle concurrent collector sigterm}
if test -e "$work"; then chmod -R u+rwX "$work" 2>/dev/null || true; rm -rf "$work"; fi
mkdir -p "$work"
pid= scope= server= server_scope= runner=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$runner"; then kill "$runner" 2>/dev/null || true; fi
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test -n "$server"; then goonix_stop_capped "$server" "$server_scope"; fi
  return "$status"
}
trap cleanup EXIT
failed=
# The controls of the post-SIGTERM check need no daemon: they exercise the
# fallback rule (only a lost connection falls back, with a correct registry
# row present an unexpected exception still fails) and the hash compare on
# a store database of this run.  They run before any daemon starts, so a
# control failure cannot be blamed on the daemon under test.
controls_status=0
GOONIX_TEST_TIMEOUT=900 goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$client" controls "$work/controls" > "$work/controls.log" 2>&1 || controls_status=$?
sed "s|^|  |" "$work/controls.log" >> "$work/client.log"
grep -E '^  .*: NO$' "$work/controls.log" || true
if test "$controls_status" -eq 0 && grep -Fqx 'controls: pass' "$work/controls.log"; then
  echo "controls: pass"
else
  echo "controls: FAIL (status $controls_status)"
  failed="$failed controls"
fi
for name in $cases; do
  fixture=$work/$name
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/substitutes" "$fixture/gate"
  {
    printf '(acl (entry '
    cat "$root/tests/keys/openpgp/signing-key.pub"
    printf ' (tag (guix import))))\n'
  } > "$fixture/etc/acl"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
  GOONIX_TEST_TIMEOUT=1200 goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
    serve "$fixture/substitutes" "$fixture/port" "$fixture/gate" > "$fixture/server.log" 2>&1
  server=$GOONIX_TEST_PID server_scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 12000); do test -s "$fixture/port" && break; kill -0 "$server"; sleep .05; done
  url=http://127.0.0.1:$(cat "$fixture/port")
  GOONIX_TEST_TIMEOUT=1200 goonix_start_capped "$root/pre-inst-env" "$daemon" \
    ${VERIFY_REPAIR_LOCK_DAEMON_FLAGS:---disable-chroot} \
    --substitute-urls="$url" --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 60000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  status=0 ended=
  GOONIX_TEST_TIMEOUT=900 goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
    run "$fixture/substitutes" "$url" "$root/tests/keys/openpgp" "$fixture/gate" t "$name" \
    > "$fixture/client.log" 2>&1 &
  runner=$!
  if test "$name" = sigterm; then
    for i in $(seq 1 12000); do test -e "$fixture/gate/term" && break; kill -0 "$runner" 2>/dev/null || break; sleep .05; done
    if test -e "$fixture/gate/term"; then
      # To the daemon's process alone (the launcher, timeout, would send it
      # on to its process group): the repair's substituter goes on, as it
      # does without the signal.
      daemon_pid=
      read -r daemon_pid _ < "/proc/$pid/task/$pid/children" || true
      kill -TERM "${daemon_pid:-$pid}"
      echo "  SIGTERM sent to the daemon" >> "$fixture/client.log"
      touch "$fixture/gate/termed"
    fi
  fi
  wait "$runner" || status=$?
  runner=
  if test "$name" = sigterm; then
    # The clients are done (or given up); the daemon must end now.
    for i in $(seq 1 12000); do kill -0 "$pid" 2>/dev/null || { ended=yes; break; }; sleep .05; done
    if test -n "$ended"; then
      echo "  the daemon ended after SIGTERM: yes"
    else
      echo "  the daemon ended after SIGTERM: NO"
      status=1
    fi
  fi
  sed "s|^|  |" "$fixture/client.log" >> "$work/client.log"
  grep -E ': NO$' "$fixture/client.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/client.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
  goonix_stop_capped "$pid" "$scope"
  goonix_stop_capped "$server" "$server_scope"
  pid= server=
done
if test -n "$failed"; then
  echo "verification with repair does not deadlock: FAIL:$failed (see $work/client.log)"
  exit 1
fi
echo "verification with repair does not deadlock: PASS"
