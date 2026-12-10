#!/usr/bin/env bash
# Collection work over a dead reference chain must grow near-linearly.
# collector-scale.scm times collect-garbage at chain sizes 600 and 2400
# (4x paths), bracketing each collection with SCALE-BEGIN/END markers.
# The verdict uses the daemon tree's CPU time around each collection:
# a collection's own work is its CPU time, while wall time on a shared
# machine also counts waiting for other load.  The pre-fix collector
# recomputed liveness with a fresh memo per path (quadratic CPU work,
# ratio near 16); the fixed one shares one memo (ratio near 4).  Assert
# CPU ratio < 8; print wall times and the wall ratio beside it.  During
# the n=2400 collection the daemon's thread states and wait channels are
# sampled every 0.5s, so a waiting daemon shows what it waits on.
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
daemon_pid= daemon_scope= sampler_pid=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "${sampler_pid:-}"; then kill "$sampler_pid" 2>/dev/null || true; fi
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

# The real daemon process under the launcher (systemd-run scope member or
# timeout's child): the descendant whose command line names the daemon.
daemon_real=
for i in $(seq 1 100); do
  for p in $(pgrep -P "$daemon_pid" 2>/dev/null || true); do
    if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$daemon"; then daemon_real=$p; break; fi
  done
  test -n "$daemon_real" && break
  # fall back to any descendant matching the daemon path
  daemon_real=$(pgrep -f "$daemon" 2>/dev/null | head -n 1 || true)
  test -n "$daemon_real" && break
  sleep .05
done
echo "SCALE-DAEMON launcher=$daemon_pid real=${daemon_real:-unknown}"

# Parse /proc/PID/stat AFTER the last ')': comm (field 2) may contain
# spaces and parentheses.  Of the rest, the 1st token is state (field 3
# overall), the 2nd ppid (4), the 12th utime (14), the 13th stime (15).
stat_fields() {
  sed 's/^.*) //' "$1/stat" 2>/dev/null
}
stat_ppid() {
  stat_fields "$1" | cut -d' ' -f2
}

tree_cpu() {
  # Sum utime+stime (clock ticks) over the launcher and its descendants.
  # Walk DOWN from the launcher (BFS over children): scanning every pid
  # in /proc and walking each one's ancestry up takes longer than short
  # processes live, so their ticks vanish mid-scan.  The tree is small.
  local total=0 p ut st c
  local -a queue=("$daemon_pid")
  while test ${#queue[@]} -gt 0; do
    p=${queue[0]}; queue=("${queue[@]:1}")
    # read into an array: with plain variables the LAST one swallows the
    # rest of the line (st would be "0 0 0 20 ..." and fail the numeric
    # guard below, silently counting nothing).
    read -r -a f < <(stat_fields "/proc/$p") || continue
    ut=${f[11]:-}; st=${f[12]:-}
    case ${ut:-} in ''|*[!0-9]*) ut=0 ;; esac
    case ${st:-} in ''|*[!0-9]*) st=0 ;; esac
    total=$((total + ut + st))
    for c in $(pgrep -P "$p" 2>/dev/null); do queue+=("$c"); done
  done
  echo "$total"
}

hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-scale.scm" >"$out/probe.log" 2>&1 &
probe_pid=$!

# Bracket each collection between its markers: CPU and wall deltas.
declare -A cpu0 wall0 cpu1 wall1
while kill -0 "$probe_pid" 2>/dev/null; do
  for n in 600 2400; do
    if grep -q "^SCALE-BEGIN n=$n\$" "$out/probe.log" 2>/dev/null && test -z "${cpu0[$n]:-}"; then
      cpu0[$n]=$(tree_cpu); wall0[$n]=$(date +%s.%N)
      echo "SCALE-BEGIN-TRACK n=$n cpu_ticks=${cpu0[$n]} wall=${wall0[$n]} loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
      if test "$n" = 2400 && test -n "${daemon_real:-}"; then
        # Sample thread states + wait channels until SCALE-END n=2400.
        (
          while ! grep -q '^SCALE-END n=2400$' "$out/probe.log" 2>/dev/null; do
            for t in /proc/"$daemon_real"/task/*; do
              test -r "$t/stat" || continue
              st=$(stat_fields "$t" | cut -d' ' -f1)
              wc=$(cat "$t/wchan" 2>/dev/null)
              printf 'STATE %s %s\n' "${st:-?}" "${wc:-?}"
            done
            sleep 0.5
          done
        ) > "$out/samples-2400.log" 2>/dev/null &
        sampler_pid=$!
      fi
    fi
    if grep -q "^SCALE-END n=$n\$" "$out/probe.log" 2>/dev/null && test -n "${cpu0[$n]:-}" && test -z "${cpu1[$n]:-}"; then
      cpu1[$n]=$(tree_cpu); wall1[$n]=$(date +%s.%N)
      echo "SCALE-END-TRACK n=$n cpu_ticks=${cpu1[$n]} wall=${wall1[$n]} loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
    fi
  done
  sleep 0.05
done
wait "$probe_pid" 2>/dev/null || true

# The n=2400 END line is the probe's last output: it may only appear
# after the loop above has already exited (no process left to watch).
# Wait for it explicitly, then take the end bracket and stop the
# sampler.  A missing end line is a harness error, never a verdict.
for i in $(seq 1 100); do
  grep -q '^SCALE-END n=2400$' "$out/probe.log" 2>/dev/null && break
  sleep 0.05
done
if ! grep -q '^SCALE-END n=2400$' "$out/probe.log" 2>/dev/null; then
  echo "HARNESS-ERROR: SCALE-END n=2400 never appeared in the probe output"
  exit 2
fi
if test -z "${cpu1[2400]:-}"; then
  cpu1[2400]=$(tree_cpu); wall1[2400]=$(date +%s.%N)
  echo "SCALE-END-TRACK n=2400 cpu_ticks=${cpu1[2400]} wall=${wall1[2400]} loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
fi
test -n "${sampler_pid:-}" && { kill "$sampler_pid" 2>/dev/null || true; wait "$sampler_pid" 2>/dev/null || true; sampler_pid=; }

if test -f "$out/samples-2400.log"; then
  echo "SCALE-SAMPLES-2400 states:"
  grep '^STATE ' "$out/samples-2400.log" | awk '{c[$2]++} END {for (s in c) printf "  %s=%d\n", s, c[s]}' | sort
  echo "SCALE-SAMPLES-2400 top-wchan:"
  grep '^STATE ' "$out/samples-2400.log" | awk '{c[$3]++} END {for (w in c) print c[w], w}' | sort -rn | head -n 8
fi

t600=$(sed -n 's/^SCALE n=600 secs=//p' "$out/probe.log")
t2400=$(sed -n 's/^SCALE n=2400 secs=//p' "$out/probe.log")
test -n "$t600" && test -n "$t2400"
test -n "${cpu0[600]:-}" && test -n "${cpu1[600]:-}" && test -n "${cpu0[2400]:-}" && test -n "${cpu1[2400]:-}"
awk -v a="$t600" -v b="$t2400" \
    -v ca=$(( (cpu1[600]-cpu0[600]) )) -v cb=$(( (cpu1[2400]-cpu0[2400]) )) -v hz="$hz" \
    -v wa0="${wall0[600]:-0}" -v wa1="${wall1[600]:-0}" -v wb0="${wall0[2400]:-0}" -v wb1="${wall1[2400]:-0}" \
  'BEGIN {
     cr = (ca > 0) ? (cb/ca) : 0;
     wr = (a > 0) ? b/a : 0;
     printf "collector-scale: cpu600=%.2fs cpu2400=%.2fs cpu-ratio=%.2f wall600=%ss wall2400=%ss wall-ratio=%.2f trackwall600=%.2f trackwall2400=%.2f\n",
            ca/hz, cb/hz, cr, a, b, wr, wa1-wa0, wb1-wb0;
     exit !(cr > 0 && cr < 8) }'
printf 'collector scale differential: PASS\n'
cleanup
trap - EXIT
