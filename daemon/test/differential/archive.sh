#!/usr/bin/env bash
# goonix: run HS-3 archive behavior against a fresh, private store.
#
# Usage: archive.sh [FIXTURE]
# FIXTURE, if given, must not exist yet; the default one in .scratch of the tree
# is made anew.
# Runs GOONIX_TEST_DAEMON (default the daemon of this tree).  For `guix
# authenticate' the daemon takes GUIX, else the scripts/guix of this tree.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-}
daemon=${GOONIX_TEST_DAEMON:-$root/guix-daemon}
guix=${GUIX:-$root/scripts/guix}
if ! test -x "$guix"; then
  echo "archive: no guix at $guix (set GUIX, or build scripts/guix)" >&2
  exit 1
fi
if test -z "$fixture"; then
  fixture=$root/.scratch/archive
  if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
elif test -e "$fixture"; then
  echo "archive: $fixture exists; name a directory which does not" >&2
  exit 1
fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/config" "$fixture/tmp"
cp "$root/tests/keys/openpgp/signing-key.sec" "$fixture/config/signing-key.sec"
cp "$root/tests/keys/openpgp/signing-key.pub" "$fixture/config/signing-key.pub"
chmod 0600 "$fixture/config/signing-key.sec"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
export GUIX_CONFIGURATION_DIRECTORY="$fixture/config" HS3_ROOT="$fixture"
export GUILE_AUTO_COMPILE=0
goonix_start_capped "$root/pre-inst-env" env GUIX="$guix" TMPDIR="$fixture/tmp" "$daemon" \
  --disable-chroot --no-substitutes --no-offload \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$scope"' EXIT
for i in $(seq 1 600); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"
# The test runner writes its log where it is run.
cd "$fixture"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/archive-check.scm"
