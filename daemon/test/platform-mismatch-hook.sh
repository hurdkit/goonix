#!/usr/bin/env bash
# A recording offload hook for platform-mismatch.sh: an `offload' request is
# appended to $PLATFORM_MISMATCH_HOOK_LOG and answered "# decline", so the
# daemon falls back to a local build.  Any other invocation (the daemon runs
# its guix helper through the same program: `substitute --query' and the
# like) goes to $PLATFORM_MISMATCH_GUIX, the tree's own client.
set -eu
if test "${1:-}" = offload; then
  log=${PLATFORM_MISMATCH_HOOK_LOG:?}
  printf 'args %s %s %s %s\n' "$2" "$3" "$4" "$5" >> "$log"
  while IFS= read -r line; do
    printf 'request %s\n' "$line" >> "$log"
    printf '# decline\n'
  done
  exit 0
fi
exec "${PLATFORM_MISMATCH_GUIX:?}" "$@"
