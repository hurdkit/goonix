#!/usr/bin/env bash
# Regression: the search for references finds all that the search which looked
# at every offset found (reference-scan.hs).  Given a store directory too, it
# runs both over the paths of a list instead, or over every item of the store,
# and prints where they differ.  Compiles the daemon's References.hs; no daemon
# or store fixture is needed.
#
# Usage: reference-scan.sh [TREE [STORE [LIST [PROCESSES [SECONDS]]]]]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
here="$root/daemon/test/differential"
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/reference-scan.XXXXXX)
trap 'rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
goonix_run_capped ghc --make -threaded -rtsopts -O2 -XGHC2024 -XBangPatterns \
  -XOverloadedStrings -XStrictData \
  -outputdir "$out/obj" -o "$out/reference-scan" \
  -i"$root/daemon/src" "$here/reference-scan.hs" \
  "$root/daemon/cbits/files.c" $gcrypt_libs
if test $# -ge 2; then
  # A whole store takes as long as it takes.
  export GOONIX_TEST_TIMEOUT=0
  every=${4:-1} status=0 pids=()
  for ((first = 0; first < every; first++)); do
    goonix_run_capped "$out/reference-scan" --store "$2" "${3:--}" "$first" "$every" "${5:-0}" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || status=1; done
  exit "$status"
else
  goonix_run_capped "$out/reference-scan" "$out"
fi
