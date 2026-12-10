#!/usr/bin/env bash
# Run collector-invalid.scm against the C++ and the Haskell daemon on
# identical fixtures and compare the printed removed/kept lines, so the
# expected sets come from the C++ run itself.  FAILS at the parent
# (the Haskell side leaves the invalid entries), PASSES after.
# Modelled on collector-links.sh and collector-midroot.sh.
# Usage: collector-invalid.sh [TREE]  (daemons via GOONIX_CXX_DAEMON /
# GOONIX_HS_DAEMON, defaults as in collector.sh)
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=${COL_INVALID_OUT:-$root/.scratch/collector-invalid}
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
  export COL_FIXTURE="$fixture" COL_SOCKET="$GUIX_DAEMON_SOCKET"
  unset GUIX
  mkfifo "$fixture/tick"
  exec 9<>"$fixture/tick"
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot --no-substitutes --listen="$GUIX_DAEMON_SOCKET" >"$out/$name.daemon.log" 2>&1
  pid=$GOONIX_TEST_PID
  scope=$GOONIX_TEST_SCOPE
  for i in $(seq 1 500); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/differential/collector-invalid.scm" >"$out/$name.out" 2>"$out/$name.err"
  rc=$?
  exec 9>&- || true
  goonix_stop_capped "$pid" "$scope" || true
  wait "$pid" 2>/dev/null || true
  echo "RUN_${name}_RC=$rc"
  return "$rc"
}

cxx_rc=0; run_one cxx "$cxx" || cxx_rc=$?
hs_rc=0; run_one hs "$hs" || hs_rc=$?
echo "CXX_RC=$cxx_rc HS_RC=$hs_rc"
grep -a 'PASS' "$out/cxx.out" >/dev/null || { echo "CXX probe did not pass:"; cat "$out/cxx.out" "$out/cxx.err"; exit 1; }
for key in A-invalid-gone A-rooted-kept A-keepers-kept A-freed \
           B-invalid-gone B-freed B-dead2-kept \
           C-building-kept C-output-present; do
  cv=$(grep -a "^$key:" "$out/cxx.out" | head -n 1)
  hv=$(grep -a "^$key:" "$out/hs.out" | head -n 1)
  echo "CMP $key cxx=[$cv] hs=[$hv]"
  test "$cv" = "$hv" || { echo "DIVERGES $key" >&2; exit 1; }
done
test "$hs_rc" -eq 0 || { echo "HS probe failed:"; cat "$out/hs.out" "$out/hs.err"; exit 1; }
printf 'collector invalid differential: PASS\n'
