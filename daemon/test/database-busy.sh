#!/usr/bin/env bash
# A database which another connection holds.  The program is database-busy.hs.
#
# Usage: database-busy.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-database-busy.XXXXXX)
trap 'rm -rf "$out"' EXIT
# A writer keeps readers out under the Hurd's default locks; elsewhere under
# dot-file locks.
if test "$(uname -s)" = GNU; then vfs=-; else vfs=unix-dotfile; fi
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XStrictData \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/database-busy" \
  "$root/daemon/test/database-busy.hs" -lsqlite3
goonix_run_capped "$out/database-busy" "$out/run" "$vfs"
