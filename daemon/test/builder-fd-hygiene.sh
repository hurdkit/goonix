#!/usr/bin/env bash
# A spawned builder must not inherit another build's log writer.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-builder-fd-hygiene.XXXXXX)
if test -z "${GOONIX_TEST_KEEP_OUTPUT:-}"; then
  trap 'rm -rf "$out"' EXIT
else
  printf 'descriptor probe output: %s\n' "$out"
fi
goonix_run_capped "$CC" -std=c99 -O2 -Wall -Wextra -Werror \
  -o "$out/builder-fd-hygiene" "$root/daemon/test/builder-fd-hygiene.c" \
  "$root/daemon/cbits/helpers.c"
goonix_run_capped "$out/builder-fd-hygiene"
if test "$(uname -s)" = GNU; then
  echo 'SKIP: forced close_range ENOSYS (no seccomp on the Hurd)'
  exit 0
fi
goonix_run_capped "$CC" -std=c99 -O2 -Wall -Wextra -Werror \
  -o "$out/deny-close-range" "$root/daemon/test/deny-close-range.c"
if goonix_run_capped "$out/deny-close-range" "$out/builder-fd-hygiene"; then
  echo 'BUILDER_FD_HYGIENE_PASS: close_range ENOSYS fallback closes unrelated writer'
else
  rc=$?
  if test "$rc" -eq 77; then
    echo 'SKIP: close_range seccomp fallback unavailable on this platform'
  else
    exit "$rc"
  fi
fi
