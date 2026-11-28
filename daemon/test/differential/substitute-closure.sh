#!/usr/bin/env bash
# Regression: the substitution of a derivation's output realises the output's
# missing references first, and only what cannot be substituted is built.
#
# C++ DerivationGoal::haveDerivation (nix/libstore/build.cc) gives every
# invalid output a substitution goal.  SubstitutionGoal::tryNext asks for the
# output's substitute and gives each of its references but the output itself
# a substitution goal of its own, which does the same; once they have ended,
# referencesValid gives the output up if one of them could not be realised,
# and tryToRun substitutes it.  Only then does outputsSubstituted build the
# derivation, after its inputs, and after an incomplete closure it tries the
# outputs' substitution once more when the inputs are realised
# (retrySubstitution).  The Haskell daemon substituted a derivation's outputs
# directly, gave up on an output with a reference that was not valid yet
# ("@ substituter-failed PATH incomplete-closure"), counted the output's
# reference to itself as such a reference, and went on to realise the
# derivation's inputs, recursively, building what had no substitute: a
# `guix shell' of a Haskell shell started to build llvm-12 for GHC's
# bootstrap chain, and bison was built instead of downloaded.  With
# build-separate-download-slots it went round for ever on a reference that
# has no substitute.
#
# The cases are in substitute-closure.scm; each builds one derivation, A, and
# compares what was substituted and what was built with what the C++ daemon
# does.  The substitutes are signed and served over HTTP, as a substitute
# server does.  Each case runs in a client of its own, with a time limit.
#
# Usage: substitute-closure.sh [DAEMON] [FIXTURE]
# Runs against DAEMON (default the daemon of this tree); both daemons must
# pass it.  root-ci-substitute-closure.sh runs the same cases as root-ci runs
# the daemon.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/substitute-closure}
client=$root/daemon/test/differential/substitute-closure.scm
cases=${SUBSTITUTE_CLOSURE_CASES:-a b c d f e/a e/b e/c e/d e/f}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/substitutes"
# The substituter accepts what the key of the client's signatures signed.
{
  printf '(acl (entry '
  cat "$root/tests/keys/openpgp/signing-key.pub"
  printf ' (tag (guix import))))\n'
} > "$fixture/etc/acl"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache" GUILE_AUTO_COMPILE=0
pid= scope= server= server_scope=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  if test -n "$server"; then goonix_stop_capped "$server" "$server_scope"; fi
  return "$status"
}
trap cleanup EXIT
# The daemon and the server outlive every case; a case has its own limit.
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-1800} \
  goonix_start_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
    serve "$fixture/substitutes" "$fixture/port" > "$fixture/server.log" 2>&1
server=$GOONIX_TEST_PID server_scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 600); do test -s "$fixture/port" && break; kill -0 "$server"; sleep .05; done
url=http://127.0.0.1:$(cat "$fixture/port")
GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-1800} \
  goonix_start_capped "$root/pre-inst-env" "$daemon" --disable-chroot \
    --substitute-urls="$url" --listen="$GUIX_DAEMON_SOCKET" > "$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .01; done
test -S "$GUIX_DAEMON_SOCKET"
failed=
for name in $cases; do
  status=0
  GOONIX_TEST_TIMEOUT=${SUBSTITUTE_CLOSURE_CASE_TIMEOUT:-120} \
    goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile "$client" \
      run "$fixture/substitutes" "$url" "$root/tests/keys/openpgp" t "$name" \
      > "$fixture/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$fixture/case.log" >> "$fixture/client.log"
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$fixture/case.log"; then
    grep -E "^$name: substituted " "$fixture/case.log"
    echo "$name: pass"
  else
    grep -E "^$name: substituted " "$fixture/case.log" || true
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "substitution realises references first: FAIL:$failed (see $fixture/client.log)"
  exit 1
fi
echo "substitution realises references first: PASS"
