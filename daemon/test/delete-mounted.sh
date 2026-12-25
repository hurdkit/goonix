#!/usr/bin/env bash
# Removing a tree leaves a file system that is mounted in it.
#
# Usage: delete-mounted.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-delete-mounted.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped "${CC:-gcc}" -std=c99 -O2 -Wall -Wextra -Werror \
  -o "$out/delete-mounted" "$root/daemon/test/delete-mounted.c" \
  "$root/daemon/cbits/files.c"
mkdir "$out/work"
goonix_run_capped unshare --user --map-root-user --mount "$out/delete-mounted" "$out/work"
