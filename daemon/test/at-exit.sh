#!/usr/bin/env bash
# Run at-exit.hs.
#
# Usage: at-exit.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/goonix-at-exit.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc -O0 -XGHC2024 -outputdir "$out/obj" -o "$out/at-exit" \
  -i"$root/daemon/src" "$root/daemon/test/at-exit.hs"
goonix_run_capped "$out/at-exit"
