#!/usr/bin/env bash
# goonix: sandbox-environment.scm inside the root-ci namespace, against the
# daemon that root-ci-part.sh started there: namespace root, build users,
# chroot builds, the bare environment of the CI runner and the store at
# /gnu/store.  It runs the checks of what builders do with /dev, and keeps
# the normalised record of what the builder saw as WORK/sandbox-environment/
# record.  With ROOT_CI_SANDBOX_REFERENCE set to the record of a run of the
# C++ daemon (the same file of a root-ci.sh run of that daemon), the record
# must be the same as well.  sandbox-environment.sh says what is recorded.
#
# Usage: root-ci-sandbox-environment.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/sandbox-environment
mkdir -p "$dir"
seed=${SANDBOX_ENVIRONMENT_SEED:-${HOME:-/nonexistent}/.cache/goonix-test-seed}
test -d "$seed" || seed=
status=0
timeout "${SANDBOX_ENVIRONMENT_TIMEOUT:-900}" env -i LC_ALL=C.UTF-8 PATH=/nonexistent \
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp" \
  GUIX_UNINSTALLED=1 \
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/sandbox-environment.scm" \
  "$dir/record" $seed > "$dir/client.log" 2>&1 || status=$?
grep -E '^[a-z-]+: (pass|FAIL)|^sandbox-environment:' "$dir/client.log" | sed 's/^/  /'
failed=
test "$status" -eq 0 || failed="checks (status $status, see $dir/client.log)"
if test -n "${ROOT_CI_SANDBOX_REFERENCE:-}"; then
  if diff -u "$ROOT_CI_SANDBOX_REFERENCE" "$dir/record" > "$dir/reference.diff"; then
    echo "  record: the reference's ($ROOT_CI_SANDBOX_REFERENCE)"
  else
    echo "  record: differs from $ROOT_CI_SANDBOX_REFERENCE:"
    grep -E '^[-+][^-+]' "$dir/reference.diff" | sed 's/^/    /'
    failed="$failed${failed:+, }record"
  fi
fi
if test -n "$failed"; then
  echo "root-ci sandbox-environment: FAIL ($failed)"
  exit 1
fi
echo "root-ci sandbox-environment: PASS"
