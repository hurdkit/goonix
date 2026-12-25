#!/usr/bin/env bash
# Regression: the daemon's own system type is the configured Guix system type
# and the local platform contract matches the C++ daemon.
#
# Compiles daemon/test/platform-contract/Main.hs against the daemon modules.
# It checks daemonSystem (the configured Goonix.Config.systemType unless the
# system setting overrides it), canBuildLocally (the Linux-only 32-bit
# aliases), sameOperatingSystemKernel and willBuildLocally.  FAILS before the
# fix: thisSystem defaulted to the literal x86_64-linux and the aliases were
# not restricted to Linux.  No daemon or namespace is needed, so it runs in
# the pre-daemon regressions.sh.
#
# Usage: platform-contract.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/platform-contract.XXXXXX)
trap 'chmod -R u+w "$out" 2>/dev/null; rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XOverloadedStrings -XStrictData \
  -package process -package directory \
  -outputdir "$out/obj" -o "$out/platform-contract" \
  -i"$root/daemon/src" "$root/daemon/test/platform-contract/Main.hs" \
  "$root/daemon/cbits/sockets.c" "$root/daemon/cbits/files.c" \
  "$root/daemon/cbits/helpers.c" "$root/daemon/cbits/logs.c" \
  $gcrypt_libs -lsqlite3 -lz -lbz2
goonix_run_capped "$out/platform-contract"
