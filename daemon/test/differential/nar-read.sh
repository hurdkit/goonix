#!/usr/bin/env bash
# Regression: a file's contents are read by its size.  The archive of a tree of
# files of many sizes is that of their bytes, and small files are not read into
# buffers of the largest read (nar-read.hs).  Compiles the daemon's Nar.hs; no
# daemon or store fixture is needed.
#
# Usage: nar-read.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
here="$root/daemon/test/differential"
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/nar-read.XXXXXX)
trap 'rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
goonix_run_capped ghc --make -threaded -rtsopts -O1 -XGHC2024 -XStrictData -XOverloadedStrings \
  -outputdir "$out/obj" -o "$out/nar-read" \
  -i"$root/daemon/src" "$here/nar-read.hs" \
  "$root/daemon/cbits/files.c" $gcrypt_libs
goonix_run_capped "$out/nar-read" "$out"
