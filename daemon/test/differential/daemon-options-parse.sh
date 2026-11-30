#!/usr/bin/env bash
# Regression: the daemon takes its command line as C++ guix-daemon does.
# Compiles the daemon's Settings module with daemon-options.hs, which checks
# parseDaemonOptions on every command line of daemon-options.cases: what it
# does with it (runs, refuses it as argp does, refuses a value, prints help,
# usage or version) and the settings it gives.  Among the cases are the
# exact lists that the Guix service passes (guix-shepherd-service in
# gnu/services/base.scm), each option of the C++ table in each spelling argp
# takes, abbreviations, and lines that C++ refuses.  daemon-options.sh runs
# the same cases against daemons.  No daemon or store needed; regressions.sh.
#
# Usage: daemon-options-parse.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
here="$root/daemon/test/differential"
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/daemon-options.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc -O0 -XGHC2024 -XOverloadedStrings -outputdir "$out/obj" \
  -o "$out/daemon-options" -i"$root/daemon/src" "$here/daemon-options.hs" > "$out/ghc.log" 2>&1 \
  || { cat "$out/ghc.log"; exit 1; }
goonix_run_capped "$out/daemon-options" "$here/daemon-options.cases"
