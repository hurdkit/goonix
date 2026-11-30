#!/usr/bin/env bash
# goonix: the daemon under test started again in the root-ci namespace, with
# the command line that the Guix service gives it as root by default
# (guix-shepherd-service in gnu/services/base.scm: options and values as
# separate arguments, --discover=yes/no, no chroot directories).  It must
# take it and build in its chroot.  Runs after the other parts, once the
# daemon that root-ci-part.sh started has ended (process DPID; it is
# stopped if it has not).  Several --chroot-directory options, which C++
# refuses by a defect, are checked by daemon-options.sh.
#
# Usage: root-ci-daemon-options.sh WORK ROOT DEV_GLP DEV_GLCP DAEMON MODE DPID
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}; daemon=${5:?daemon}; mode=${6:?mode}; dpid=${7:-}
dir=$work/daemon-options
mkdir -p "$dir"
if test -n "$dpid" && kill -0 "$dpid" 2>/dev/null; then
  kill -TERM "$dpid" 2>/dev/null
  for i in $(seq 1 600); do kill -0 "$dpid" 2>/dev/null || break; sleep .05; done
  kill -KILL "$dpid" 2>/dev/null || true
fi
socket=/var/guix/daemon-socket/socket
rm -f "$socket"
arguments=(--build-users-group guixbuild --max-silent-time 3600 --timeout 86400
  --log-compression gzip --discover=no
  --substitute-urls "https://bordeaux.guix.gnu.org https://ci.guix.gnu.org")
if test "$mode" = worktree; then
  env -i TMPDIR="$work/build" LC_ALL=C.UTF-8 PATH=/nonexistent \
    GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp" GUIX_UNINSTALLED=1 \
    GUIX_SANDBOX="$root/guix-sandbox" \
    "$daemon" "${arguments[@]}" --no-offload > "$dir/daemon.log" 2>&1 &
else
  env -i TMPDIR="$work/build" LC_ALL=C.UTF-8 PATH=/nonexistent \
    "$daemon" "${arguments[@]}" > "$dir/daemon.log" 2>&1 &
fi
pid=$!
trap 'kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null' EXIT
for i in $(seq 1 200); do test -S "$socket" && break; kill -0 "$pid" 2>/dev/null || break; sleep .1; done
if ! test -S "$socket"; then
  echo "  the daemon takes the service's command line: NO"
  sed 's/^/    /' "$dir/daemon.log" | head -5
  echo "root-ci daemon-options: FAIL (see $dir/daemon.log)"
  exit 1
fi
echo "  the daemon takes the service's command line: yes"
status=0
timeout 300 env -i LC_ALL=C.UTF-8 PATH=/nonexistent \
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp" GUIX_UNINSTALLED=1 \
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/root-ci-daemon-options.scm" \
  > "$dir/client.log" 2>&1 || status=$?
grep -E '^  ' "$dir/client.log" || true
if test "$status" -eq 0 && grep -Fqx "daemon-options: pass" "$dir/client.log"; then
  echo "root-ci daemon-options: PASS"
else
  echo "root-ci daemon-options: FAIL (status $status; see $dir/client.log)"
  exit 1
fi
