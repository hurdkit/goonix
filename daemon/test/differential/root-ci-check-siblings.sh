#!/usr/bin/env bash
# goonix: the cases of check-siblings.scm inside the root-ci namespace,
# against the daemon that root-ci-part.sh started there: namespace root,
# build users, chroot builds, the bare environment of the CI runner and the
# store at /gnu/store.
#
# Usage: root-ci-check-siblings.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/check-siblings
mkdir -p "$dir"
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/check-siblings.scm")
failed=
for name in ${CHECK_SIBLINGS_CASES:-siblings control}; do
  status=0
  timeout "${CHECK_SIBLINGS_CASE_TIMEOUT:-300}" "${client[@]}" root "$name" \
    > "$dir/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$dir/case.log" >> "$dir/client.log"
  grep -E ': NO$' "$dir/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$dir/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "root-ci check-siblings: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci check-siblings: PASS"
