#!/usr/bin/env bash
# Deterministic C-level regression for goonix_restore_node's write loop in
# daemon/cbits/files.c.
#
# A write() returning 0 for a nonempty request is zero progress, and errno is
# only meaningful after a negative return.  The old code
#   if (n <= 0) { int saved = errno; close(fd); errno = saved; return -1; }
# reported -1 with whatever errno was already set (EAGAIN, EINTR, 0, ...); the
# fix keeps a negative return's errno (EINTR still retried) and maps n == 0 to
# EIO.  restore-zero-write-test.c scripts write() through -Wl,--wrap=write and
# links the actual files.c; it needs only libc and errno.
#
# Usage: restore-zero-write.sh [FILES_C]
#   FILES_C defaults to this tree's daemon/cbits/files.c.  Point it at an
#   older files.c (e.g. `git show HEAD:daemon/cbits/files.c`) to demonstrate
#   the failure: the stale-errno cases FAIL there and PASS on the fixed tree.
set -uo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
files_c=${1:-$root/daemon/cbits/files.c}
test -f "$files_c" || { echo "no files.c: $files_c"; exit 2; }
cc=${CC:-cc}
command -v "$cc" >/dev/null 2>&1 || cc=$(command -v gcc || command -v clang)
test -n "$cc" || { echo "no C compiler"; exit 2; }
# Private work dir (binaries, compiler errors, test files); removed on any exit,
# including a signal, so nothing is left behind and no path is predictable.
out=$(mktemp -d /tmp/restore-zero-write.XXXXXX) || exit 2
trap 'rm -rf "$out"' EXIT INT TERM HUP
echo "files.c: $files_c"
if ! "$cc" -O2 -Wall -Wextra -Wl,--wrap=write -I "$root/daemon/cbits" \
     -o "$out/restore-zero-write-test" \
     "$root/daemon/test/differential/restore-zero-write-test.c" "$files_c" \
     2>"$out/cc.err"; then
  echo "COMPILE FAILED:"; cat "$out/cc.err"; exit 2
fi
"$out/restore-zero-write-test" "$out"
exit $?
