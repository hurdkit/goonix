#!/usr/bin/env bash
# Regression: the processes of a build are not taken to be gone when the daemon
# cannot look for them for want of descriptors.  processes-unseen-test.c asks
# the daemon's own helpers.c about its own process group under a low limit.
#
# Usage: processes-unseen.sh [CBITS]
#   CBITS holds the helpers.c to compile, by default this tree's.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cbits=${1:-$root/daemon/cbits}
cc=${CC:-cc}
command -v "$cc" >/dev/null 2>&1 || cc=$(command -v gcc || command -v clang)
out=$(mktemp -d /tmp/goonix-processes-unseen.XXXXXX)
trap 'rm -rf "$out"' EXIT INT TERM HUP
"$cc" -O1 -Wall -I "$cbits" -o "$out/test" "$root/daemon/test/processes-unseen-test.c"
"$out/test"
