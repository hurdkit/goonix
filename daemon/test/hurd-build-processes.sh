#!/usr/bin/env bash
# The Hurd's part of running builds (daemon/cbits/hurd.c), without a daemon:
# end a build user's processes or a group, tell translated nodes apart.
# Needs a Hurd and root.  PROBE names an already built test program; without
# it CC builds one.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
if test "$(uname -s)" != GNU || test "$(id -u)" != 0; then
  echo 'SKIP: needs a Hurd and root'
  exit 77
fi
# Ending gives up only after some minutes, which one case waits for.
: "${GOONIX_TEST_TIMEOUT:=900}"
out=$(mktemp -d /tmp/goonix-hurd-build.XXXXXX)
# The build user runs the program too.
chmod 755 "$out"
# Nothing here is removed by walking the tree: a node may still be translated,
# and then leads elsewhere.
trap 'rm -f "$out/hurd-build-processes"; rmdir "$out/nodes" "$out" 2>/dev/null || true' EXIT
mkdir -m 755 "$out/nodes"
if test -n "${PROBE:-}"; then
  cp "$PROBE" "$out/hurd-build-processes"
  chmod 755 "$out/hurd-build-processes"
else
  goonix_run_capped "${CC:-gcc}" -std=gnu99 -O2 -Wall -Wextra -Werror -pthread \
    -o "$out/hurd-build-processes" "$root/daemon/test/hurd-build-processes.c" \
    "$root/daemon/cbits/hurd.c"
  chmod 755 "$out/hurd-build-processes"
fi
goonix_run_capped "$out/hurd-build-processes" "$out/nodes"
