#!/usr/bin/env bash
# A build hook for build-failure.sh.  It accepts the derivations named
# NAME-hook-exit-N and ends with status N (or by SIGKILL for "signal")
# without building anything; it declines every other one.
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
    *) printf '# decline\n' ;;
  esac
done
