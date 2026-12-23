#!/usr/bin/env bash
# A builder's process group is ended also when the first thread of one of its
# processes has ended and another runs.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-end-group.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped "$CC" -std=c99 -O2 -Wall -Wextra -Werror -pthread \
  -o "$out/end-group" "$root/daemon/test/end-group.c" \
  "$root/daemon/cbits/helpers.c"
goonix_run_capped "$out/end-group"
