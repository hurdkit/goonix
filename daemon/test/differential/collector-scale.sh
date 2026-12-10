#!/usr/bin/env bash
# H8: collection time over a dead reference chain must grow near-linearly.
# collector-scale.scm times collect-garbage at chain sizes 600 and 2400
# (4x paths).  The pre-fix collector recomputed liveness with a fresh memo
# per path: quadratic, ratio near 16.  Assert ratio < 8 and print both
# times.  Fails at the parent (ratio), passes after.
# Usage: collector-scale.sh DAEMON [OUTDIR]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:?Haskell daemon required}
out=${2:-$root/.scratch/collector-scale}
mkdir -p "$out"
find "$out" -mindepth 1 -maxdepth 1 -exec chmod -R u+rwX {} + 2>/dev/null || true
find "$out" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
out=$(CDPATH= cd -- "$out" && pwd)
fixture=$(mktemp -d /tmp/goonix-col-scale-XXXXXX)
socket=$fixture/s
daemon_pid= daemon_scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$daemon_pid"; then goonix_stop_capped "$daemon_pid" "$daemon_scope" || status=$?; fi
  if test "$status" -ne 0; then cp -a "$fixture" "$out/fixture" || true; fi
  rm -rf "$fixture"
  if test "$status" -eq 0; then
    chmod -R u+rwX "$out" 2>/dev/null || true
    rm -rf "$out"
  fi
  return "$status"
}
trap cleanup EXIT
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUILE_AUTO_COMPILE=0
export COL_FIXTURE="$fixture" COL_SOCKET="$socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
unset GUIX
mkdir -p "$NIX_STORE_DIR" "$GUIX_DATABASE_DIRECTORY" "$GUIX_STATE_DIRECTORY"
goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --listen="$socket" >"$out/daemon.log" 2>&1
daemon_pid=$GOONIX_TEST_PID daemon_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 500); do test -S "$socket" && break; kill -0 "$daemon_pid"; sleep .01; done
test -S "$socket"
kill -0 "$daemon_pid"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-scale.scm" >"$out/probe.log" 2>&1
t600=$(sed -n 's/^SCALE n=600 secs=//p' "$out/probe.log")
t2400=$(sed -n 's/^SCALE n=2400 secs=//p' "$out/probe.log")
test -n "$t600" && test -n "$t2400"
awk -v a="$t600" -v b="$t2400" 'BEGIN { r = (a > 0) ? b/a : 0;
  printf "collector-scale: t600=%ss t2400=%ss ratio=%.2f\n", a, b, r;
  exit !(r > 0 && r < 8) }'
printf 'collector scale differential: PASS\n'
cleanup
trap - EXIT
