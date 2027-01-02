#!/usr/bin/env bash
# A node with a passive translator on it is the builder's or a user's: the
# daemon must not start it when it looks at the node (on the Hurd even lstat
# starts one), and a collection must finish although the translator never
# answers.  A builder makes its output a directory with a file and a passive
# translator on it, and fails: nothing of that may stay in the store.  Then a
# collection meets such a node, as an older daemon could leave one.  The
# translator writes a marker when it is started, and the builder one when it has
# set the translator: without that nothing is tested.
# The client is in translator-node.scm.
#
# Passive translators exist only on the Hurd: on any other system the test says
# so and ends with 77.
#
# Usage: translator-node.sh [DAEMON] [FIXTURE]
# Runs DAEMON (default the daemon of this tree).
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
if test "$(uname -s)" != GNU; then
  echo 'SKIP: a passive translator exists only on the Hurd'
  exit 77
fi
settrans=$(command -v settrans || true)
if test -z "$settrans"; then
  echo 'SKIP: settrans, which sets a passive translator, is not here'
  exit 77
fi
# The builder and the translator start without a PATH.
TRANSLATOR_NODE_PATH=$(dirname "$settrans"):$(dirname "$(command -v mkdir)")
export TRANSLATOR_NODE_PATH
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
fixture=${2:-$root/.scratch/translator-node}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0
# Each client call has its own limit: a collection which waits for a
# translator that never answers must not eat the test's whole time.
step_limit=${TRANSLATOR_NODE_STEP_TIMEOUT:-120}

pid= scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  return "$status"
}
trap cleanup EXIT

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
mkdir -p "$(dirname "$fixture")"
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/markers"
# The builder and the translator are another user's processes.
chmod 1777 "$fixture/markers"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"

sandbox=
if goonix_no_sandbox; then sandbox=--disable-chroot; fi

goonix_start_capped "$root/pre-inst-env" "$daemon" $sandbox --no-substitutes \
  --no-offload --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 1200); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

status=0
client() { # step arm; the client's own exit status; a timeout is a failure
  local step=$1 arm=$2
  local rc=0
  timeout "$step_limit" "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/translator-node.scm" "$step" "$arm" \
    >"$fixture/$step-$arm.log" 2>&1 || rc=$?
  grep -E '^(PASS|FAIL) |^  ' "$fixture/$step-$arm.log" || true
  if test "$rc" -eq 124; then
    echo "FAIL the $step step did not end in $step_limit s"
    rc=1
  fi
  if grep -q '^FAIL ' "$fixture/$step-$arm.log"; then rc=1; fi
  return "$rc"
}

arm() { # name answer
  local name=$1 answer=$2
  export TRANSLATOR_NODE_MARKER="$fixture/markers/started-$name"
  export TRANSLATOR_NODE_SET="$fixture/markers/set-$name"
  rm -f "$TRANSLATOR_NODE_MARKER" "$TRANSLATOR_NODE_SET"
  echo "=== $name: a translator that $(test "$answer" = never && echo never answers || echo ends at once)"
  client build "$answer" || status=1
  # What is left: the translator of the build, on a directory with a file.
  local script
  script=$(echo "$NIX_STORE_DIR"/*-translator-"$answer".sh)
  export TRANSLATOR_NODE_LEFT="$NIX_STORE_DIR/00000000000000000000000000000000-left-$name"
  mkdir "$TRANSLATOR_NODE_LEFT"
  echo x >"$TRANSLATOR_NODE_LEFT/x"
  settrans -p "$TRANSLATOR_NODE_LEFT" /bin/sh "$script"
  client gc "$answer" || status=1
}

arm exit exit
arm never never

if test "$status" -ne 0; then tail -20 "$fixture/daemon.log" >&2; fi
exit "$status"
