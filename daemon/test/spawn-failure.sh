#!/usr/bin/env bash
# What fails between fork and exec of a builder is reported in C++'s words.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-spawn-failure.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped "${CC:-cc}" -std=c99 -O2 -Wall -Wextra -Werror \
  -o "$out/spawn-failure" "$root/daemon/test/spawn-failure.c" \
  "$root/daemon/cbits/helpers.c"
goonix_run_capped "$out/spawn-failure"
