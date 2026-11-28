#!/usr/bin/env bash
# goonix: the cases of keep-valid-outputs.scm inside the root-ci namespace,
# against the daemon that root-ci-part.sh started there: namespace root,
# build users, chroot builds, the bare environment of the CI runner and the
# store at /gnu/store.  The builders reach the gate directory through
# build-extra-chroot-dirs, which the client sets.  This is the comparison
# with the C++ daemon: both daemons must pass it (keep-valid-outputs.sh says
# why the C++ daemon cannot without a chroot).
#
# Usage: root-ci-keep-valid-outputs.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/keep-valid-outputs
mkdir -p "$dir/gate"
mkfifo "$dir/gate/tick"
chmod 0777 "$dir/gate"
chmod 0666 "$dir/gate/tick"
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/keep-valid-outputs.scm")
failed=
for name in ${KEEP_VALID_OUTPUTS_CASES:-a b c d e-check e-check-differs e-repair}; do
  status=0
  timeout "${KEEP_VALID_OUTPUTS_CASE_TIMEOUT:-180}" "${client[@]}" "$dir/gate" "$name" \
    > "$dir/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$dir/case.log" >> "$dir/client.log"
  grep -E '^  .*: NO$' "$dir/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$dir/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "root-ci keep-valid-outputs: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci keep-valid-outputs: PASS"
