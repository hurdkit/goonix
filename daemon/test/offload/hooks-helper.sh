#!/usr/bin/env bash
# The build hook of offload-hooks.sh.  What it answers to an offer goes by the
# name of the derivation.  It notes its process ID, and an offer which comes
# before it has answered the last one.  Arguments: SYSTEM SILENT TRACE TIMEOUT.
dir=${OFFLOAD_HOOKS_DIR:?}
echo $$ >>"$dir/pids"
# The daemon lets one goal at a time have a hook.  One which has had no offer
# for long is one which the daemon has lost, and it goes, as a real hook does
# at the end of its input.
while read -t 10 -r slot platform drv features; do
  name=${drv##*/}
  name=${name#*-}
  name=${name%.drv}
  case $name in
    *-bogus) pause=2 reply=bogus ;;
    *-accept) pause=2 reply=accept ;;
    *-soon) pause=1 reply=accept ;;
    *-slow) pause=8 reply=decline ;;
    *) pause=1 reply=decline ;;
  esac
  sleep "$pause"
  if read -t 0.2 -r more; then
    echo "$$ had $more while it answered for $name" >>"$dir/overlap"
  fi
  echo "# $reply" >&2
  if test "$reply" = accept; then
    read -r inputs
    read -r outputs
    # One which takes its time over the build, so that it can be stopped.
    case $name in *-soon) sleep 8 ;; esac
    exit 1
  fi
done
