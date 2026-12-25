#!/usr/bin/env bash
# A database left in write-ahead-log mode is set back where this SQLite
# cannot read one so, as on the Hurd.  The program is database-wal.hs.
#
# Usage: database-wal.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-database-wal.XXXXXX)
trap 'rm -rf "$out"' EXIT
# A writer with shared memory and a VFS without: on the Hurd fcntl locks and
# the default, elsewhere the default and dot-file locks.
if test "$(uname -s)" = GNU
then writer=unix-posix plain=-
else writer=- plain=unix-dotfile
fi
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XStrictData \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/database-wal" \
  "$root/daemon/test/database-wal.hs" -lsqlite3
goonix_run_capped "$out/database-wal" "$out/run" "$writer" "$plain"
