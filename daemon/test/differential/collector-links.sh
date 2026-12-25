#!/usr/bin/env bash
# Run collector-links.scm against the C++ and the Haskell daemon on
# identical fixtures and diff the normalised outputs (deleted sets are
# checked inside the probe; freed figures and orphan counts are printed
# and compared here).  FAILS at the parent (Haskell side diverges),
# PASSES after.  Modelled on collector.sh.
# Usage: collector-links.sh [TREE]  (daemons via GOONIX_CXX_DAEMON /
# GOONIX_HS_DAEMON, defaults as in collector.sh)
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=${COL_LINKS_OUT:-$root/.scratch/h8-collector-links}
if test -e "$out"; then chmod -R u+rwX "$out" 2>/dev/null || true; rm -rf "$out"; fi
mkdir -p "$out"
cxx=${GOONIX_CXX_DAEMON:-$root/.scratch/hs0-cxx-daemon}
hs=${GOONIX_HS_DAEMON:-$root/guix-daemon}
for daemon in "$cxx" "$hs"; do test -x "$daemon" || { echo "no daemon: $daemon" >&2; exit 2; }; done
export GUILE_AUTO_COMPILE=0

run_one() {
  name=$1 daemon=$2 fixture=$out/$name
  mkdir -p "$fixture/store" "$fixture/db" "$fixture/var"
  export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
  export COL_LOCAL_STATE="$fixture/var"
  export COL_FIXTURE="$fixture" COL_SOCKET="$GUIX_DAEMON_SOCKET"
  unset GUIX
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --listen="$GUIX_DAEMON_SOCKET" >"$out/$name.daemon.log" 2>&1
  pid=$GOONIX_TEST_PID
  scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 500); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-links.scm" >"$out/$name.out" 2>"$out/$name.err"
  rc=$?
  goonix_stop_capped "$pid" "$scope" || true
  wait "$pid" 2>/dev/null || true
  echo "RUN_${name}_RC=$rc"
  return "$rc"
}

cxx_rc=0; run_one cxx "$cxx" || cxx_rc=$?
hs_rc=0; run_one hs "$hs" || hs_rc=$?
echo "CXX_RC=$cxx_rc HS_RC=$hs_rc"
grep -a 'PASS' "$out/cxx.out" >/dev/null || { echo "CXX probe did not pass:"; cat "$out/cxx.out" "$out/cxx.err"; exit 1; }
# Unbounded scenarios (A, C) compare exact deleted sets; bounded ones
# (B, D) compare only the count: which dead paths die under --max-freed
# is order-dependent (C++ shuffles, gc.cc:765-768; Haskell walks database
# order).  The probe asserts containment and live survival for B and D.
for key in A-deleted A-freed A-orphans B-deleted-count B-freed B-orphans C-deleted C-freed C-orphans D-deleted-count D-freed D-orphans; do
  cv=$(grep -a "^$key:" "$out/cxx.out" | head -n 1)
  hv=$(grep -a "^$key:" "$out/hs.out" | head -n 1)
  echo "CMP $key cxx=[$cv] hs=[$hv]"
  test "$cv" = "$hv" || { echo "DIVERGES $key" >&2; exit 1; }
done
test "$hs_rc" -eq 0 || { echo "HS probe failed:"; cat "$out/hs.out" "$out/hs.err"; exit 1; }
printf 'collector links differential: PASS\n'
