#!/usr/bin/env bash
# goonix: the cases of parallel-store-writes.scm inside the root-ci
# namespace, against the daemon that root-ci-part.sh started there:
# namespace root, build users (a builtin download writes its output in the
# store as one), chroot builds, the bare environment of the CI runner and
# the store at /gnu/store, whose mode the daemon set when it started.  The
# payloads are served over HTTP on a free port of the loopback interface.
#
# Usage: root-ci-parallel-store-writes.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/parallel-store-writes
mkdir -p "$dir/payloads"
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/parallel-store-writes.scm")
"${client[@]}" serve "$dir/payloads" "$dir/port" > "$dir/server.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null; wait "$server" 2>/dev/null' EXIT
for i in $(seq 1 600); do test -s "$dir/port" && break; kill -0 "$server" 2>/dev/null || break; sleep .05; done
if ! test -s "$dir/port"; then
  echo "root-ci parallel-store-writes: FAIL (the payload server did not start)"
  exit 1
fi
url=http://127.0.0.1:$(cat "$dir/port")
failed=
for name in ${PARALLEL_STORE_WRITES_CASES:-parallel cancel}; do
  status=0
  timeout "${PARALLEL_STORE_WRITES_CASE_TIMEOUT:-900}" "${client[@]}" \
    run "$dir/payloads" "$url" root "$name" > "$dir/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$dir/case.log" >> "$dir/client.log"
  grep -E '^  (the request|outputs valid|store directory mode|attempt)|: NO$' "$dir/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$dir/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "root-ci parallel-store-writes: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci parallel-store-writes: PASS"
