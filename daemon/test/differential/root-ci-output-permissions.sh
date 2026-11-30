#!/usr/bin/env bash
# goonix: the mode case of output-permissions.scm inside the root-ci
# namespace, against the daemon that root-ci-part.sh started there:
# namespace root, build users, chroot builds, the bare environment of the CI
# runner and the store at /gnu/store.  The owner case needs builds without a
# chroot and is run by output-permissions.sh.
#
# Usage: root-ci-output-permissions.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/output-permissions
mkdir -p "$dir/shared"
chmod 1777 "$dir/shared"
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/output-permissions.scm")
failed=
for name in ${OUTPUT_PERMISSIONS_CASES:-mode}; do
  status=0
  timeout "${OUTPUT_PERMISSIONS_CASE_TIMEOUT:-300}" "${client[@]}" \
    root "$name" "$dir/shared" > "$dir/case.log" 2>&1 || status=$?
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
  echo "root-ci output-permissions: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci output-permissions: PASS"
