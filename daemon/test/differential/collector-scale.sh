#!/usr/bin/env bash
# Collection time over a dead reference chain must grow near-linearly.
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

# Around the whole timed probe, record the daemon tree's CPU time, the
# wall time and loadavg.  A wall-clock blow-up
# with little CPU means the daemon was WAITING (busy-retry sleeps,
# lock backoff), not working; comparable CPU means it was working
# (or starved).  Recorded at probe start and end; printed either way.
tree_cpu() {
  # Sum utime+stime (clock ticks) over the launcher and its descendants.
  local total=0 p ppid ut st
  for p in /proc/[0-9]*; do
    test -r "$p/stat" || continue
    ppid=$(awk '{print $4}' "$p/stat" 2>/dev/null) || continue
    # descendant check: walk parents up to the launcher (bounded)
    local cur=$ppid depth=0 found=0
    while test "$cur" -gt 1 && test "$depth" -lt 20; do
      if test "$cur" = "$daemon_pid"; then found=1; break; fi
      cur=$(awk '{print $4}' "/proc/$cur/stat" 2>/dev/null) || break
      depth=$((depth + 1))
    done
    test "$found" = 1 || { test "${p#/proc/}" = "$daemon_pid" || continue; }
    read -r ut st < <(awk '{print $14, $15}' "$p/stat" 2>/dev/null) || continue
    total=$((total + ${ut:-0} + ${st:-0}))
  done
  echo "$total"
}
probe_wall0=$(date +%s.%N)
probe_cpu0=$(tree_cpu)
echo "SCALE-PROBE-START wall=$probe_wall0 cpu_ticks=$probe_cpu0 loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-scale.scm" >"$out/probe.log" 2>&1
probe_wall1=$(date +%s.%N)
probe_cpu1=$(tree_cpu)
hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
awk -v w0="$probe_wall0" -v w1="$probe_wall1" -v c0="$probe_cpu0" -v c1="$probe_cpu1" -v hz="$hz" \
  'BEGIN { printf "SCALE-PROBE cpu_secs=%.2f wall_secs=%.2f loadavg=%s\n", (c1-c0)/hz, w1-w0, "" }'
echo "SCALE-PROBE-END loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
t600=$(sed -n 's/^SCALE n=600 secs=//p' "$out/probe.log")
t2400=$(sed -n 's/^SCALE n=2400 secs=//p' "$out/probe.log")
test -n "$t600" && test -n "$t2400"
awk -v a="$t600" -v b="$t2400" 'BEGIN { r = (a > 0) ? b/a : 0;
  printf "collector-scale: t600=%ss t2400=%ss ratio=%.2f\n", a, b, r;
  exit !(r > 0 && r < 8) }'
printf 'collector scale differential: PASS\n'
cleanup
trap - EXIT
