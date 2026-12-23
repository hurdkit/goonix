#!/usr/bin/env bash
# A builder that is ended right after it was started is ended.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-spawn-group.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped "$CC" -std=c99 -O2 -Wall -Wextra -Werror -pthread \
  -o "$out/spawn-group" "$root/daemon/test/spawn-group.c" \
  "$root/daemon/cbits/helpers.c"
goonix_run_capped "$out/spawn-group"
