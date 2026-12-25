#!/usr/bin/env bash
# A build hook for build-failure.sh.  It accepts the derivations named
# NAME-hook-exit-N and ends with status N (or by SIGKILL for "signal")
# without building anything, and those named NAME-hook-log, for which it writes
# 200 lines of builder output and ends with status 0; it declines every other
# one.
set -u
test "${1:-}" = offload || exit 97
while read -r _willing _platform drv _features; do
  case $drv in
    *-hook-exit-*)
      printf '# accept\n'
      read -r _inputs
      read -r _outputs
      code=${drv##*-hook-exit-}
      code=${code%.drv}
      if test "$code" = signal; then kill -KILL $$; fi
      exit "$code" ;;
    *-hook-log.drv)
      printf '# accept\n'
      read -r _inputs
      read -r _outputs
      i=0
      while test "$i" -lt 200; do
        printf '0123456789012345678901234567890123456789\n' >&4
        i=$((i + 1))
      done
      exit 0 ;;
    *) printf '# decline\n' ;;
  esac
done
