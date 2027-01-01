#!/usr/bin/env bash
# Regression: --check compares with outputs that are there.  One whose outputs
# are not all there, after what can be substituted, is refused before anything
# is built.  In the sandbox a check builds at the outputs' own paths, so that an
# output which holds its path in a form that cannot be rewritten is no
# difference.  A check of a content-addressed derivation compares content
# addresses: it needs a choice or a record of a build for each content output,
# and each output with a declared hash.  The cases are in check-outputs.scm.
#
# Usage: check-outputs.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree) with and without the sandbox,
# on GNU/Hurd without only: the daemon builds without a chroot there.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixtures=${2:-$root/.scratch/check-outputs}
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

modes='sandboxed direct'
if test "$(uname -s)" = GNU; then
  echo 'SKIP: check-outputs sandboxed (the daemon has no chroot on GNU/Hurd)'
  modes=direct
fi
status=0
for mode in $modes; do
  fixture=$fixtures/$mode
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
  mkdir -p "$fixtures"
  "$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
  mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/signal" "$fixture/substituter-data"
  # The keys which sign the records of content-addressed builds.
  cp "$root/tests/keys/openpgp/signing-key.sec" \
     "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
  chmod 400 "$fixture/etc/signing-key.sec"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
  export XDG_CACHE_HOME="$fixture/cache" CHECK_SIGNAL="$fixture/signal"
  export CHECK_MODE="$mode"
  export GUIX_BINARY_SUBSTITUTE_URL="file://$fixture/substituter-data"
  export GUIX_ALLOW_UNAUTHENTICATED_SUBSTITUTES=yes
  if test "$mode" = sandboxed; then
    sandbox=--chroot-directory="$fixture/signal"
  else
    sandbox=--disable-chroot
  fi
  goonix_start_capped "$root/pre-inst-env" "$daemon" --no-offload "$sandbox" \
    --substitute-urls="$GUIX_BINARY_SUBSTITUTE_URL" --listen="$GUIX_DAEMON_SOCKET" \
    >"$fixture/daemon.log" 2>&1
  pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/check-outputs.scm" >"$fixture/client.log" 2>&1 || status=1
  grep -E '^(PASS|FAIL) ' "$fixture/client.log" | sed "s/\$/ ($mode)/" ||
    { status=1; tail -30 "$fixture/client.log"; }
  if grep -q '^FAIL ' "$fixture/client.log"; then status=1; fi
  goonix_stop_capped "$pid" "$scope"
  pid=
done
exit "$status"
