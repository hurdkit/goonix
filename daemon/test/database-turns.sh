#!/usr/bin/env bash
# One process turn for a database whose VFS locks exclusively.  On Linux run
# with VFS `unix-dotfile' (exclusive locks, like the Hurd's default flock VFS),
# on the Hurd with its default VFS (`-').
#
# Usage: database-turns.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-database-turns.XXXXXX)
trap 'rm -rf "$out"' EXIT
if test "$(uname -s)" = GNU; then vfs=-; else vfs=unix-dotfile; fi
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XStrictData \
  -package process -package directory \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/database-turns" \
  "$root/daemon/test/database-turns.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/database-turns" "$out/run" "$vfs"
