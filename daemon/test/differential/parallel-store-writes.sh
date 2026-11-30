#!/usr/bin/env bash
# Regression: builds that run in parallel leave the store directory with its
# mode, so that builders that write to it as build users can, and a build
# cancelled while it registers its outputs leaves none of them registered and
# missing from disk.  See parallel-store-writes.scm for the cases:
#   parallel  fixed-output downloads (builtin:download, which writes its
#             output in the store as a build user) and plain builds with
#             outputs of a few MiB, in turn, three at a time (the test's
#             namespaces have three build users): every one succeeds, every
#             output is valid and on disk, and the store directory has the
#             mode it had before all the while;
#   cancel    a derivation with many outputs, its request cancelled as soon
#             as one of them is valid, a few times: an output that is valid
#             is on disk.
#
# Usage: parallel-store-writes.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree), without a chroot and
# without build users; the store directory is given the mode 1775 that a
# daemon with build users gives it.  PARALLEL_STORE_WRITES_DAEMON_FLAGS
# replaces --disable-chroot, and PARALLEL_STORE_WRITES_READ_ONLY_STORE=yes
# makes the store a read-only bind mount, for a run as root of a user
# namespace with build users, as a host mounts its store.  The downloads run
# the guix of this tree, or PARALLEL_STORE_WRITES_GUIX, for build users that
# cannot read this tree.
# root-ci-parallel-store-writes.sh runs the cases as root-ci runs the daemon.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/parallel-store-writes}
client=$root/daemon/test/differential/parallel-store-writes.scm
cases=${PARALLEL_STORE_WRITES_CASES:-parallel cancel}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/payloads"
chmod 1775 "$fixture/store"
if test "${PARALLEL_STORE_WRITES_READ_ONLY_STORE:-}" = yes; then
  mount --bind "$fixture/store" "$fixture/store"
  mount -o remount,bind,ro "$fixture/store"
fi
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
pid= scope= server= server_scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test -n "$server"; then goonix_stop_capped "$server" "$server_scope"; fi
  return "$status"
}
trap cleanup EXIT
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-1800} \
  goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
    serve "$fixture/payloads" "$fixture/port" > "$fixture/server.log" 2>&1
server=$GOONIX_TEST_PID server_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 600); do test -s "$fixture/port" && break; kill -0 "$server"; sleep .05; done
url=http://127.0.0.1:$(cat "$fixture/port")
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-1800} \
  goonix_start_capped "$root/pre-inst-env" \
    env ${PARALLEL_STORE_WRITES_GUIX:+GUIX="$PARALLEL_STORE_WRITES_GUIX"} "$daemon" \
    ${PARALLEL_STORE_WRITES_DAEMON_FLAGS:---disable-chroot} --no-substitutes --max-jobs=3 \
    --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${PARALLEL_STORE_WRITES_CASE_TIMEOUT:-900} \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
      run "$fixture/payloads" "$url" t "$name" > "$fixture/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$fixture/case.log" >> "$fixture/client.log"
  grep -E '^  (the request|outputs valid|store directory mode|attempt)|: NO$' "$fixture/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "parallel store writes: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "parallel store writes: PASS"
