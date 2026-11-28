#!/usr/bin/env bash
# goonix: the cases of substitute-closure.scm inside the root-ci namespace,
# against the daemon that root-ci-part.sh started there: namespace root,
# build users, chroot builds, the bare environment of the CI runner and the
# store at /gnu/store.  The daemon's substituter authenticates the
# substitutes as on a CI machine: /etc/guix is bound, in this mount namespace,
# to a directory whose ACL holds the key that the client signs them with, and
# they are served over HTTP on a free port of the loopback interface.
#
# Usage: root-ci-substitute-closure.sh WORK ROOT DEV_GLP DEV_GLCP
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}
dir=$work/substitute-closure
mkdir -p "$dir/etc-guix" "$dir/substitutes"
{
  printf '(acl (entry '
  cat "$root/tests/keys/openpgp/signing-key.pub"
  printf ' (tag (guix import))))\n'
} > "$dir/etc-guix/acl"
if ! mount --bind "$dir/etc-guix" /etc/guix; then
  echo "root-ci substitute-closure: FAIL (cannot bind $dir/etc-guix to /etc/guix)"
  exit 1
fi
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/substitute-closure.scm")
"${client[@]}" serve "$dir/substitutes" "$dir/port" > "$dir/server.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null; wait "$server" 2>/dev/null; umount /etc/guix 2>/dev/null' EXIT
for i in $(seq 1 600); do test -s "$dir/port" && break; kill -0 "$server" 2>/dev/null || break; sleep .05; done
if ! test -s "$dir/port"; then
  echo "root-ci substitute-closure: FAIL (the substitute server did not start)"
  tail -5 "$dir/server.log"
  exit 1
fi
url=http://127.0.0.1:$(cat "$dir/port")
failed=
for name in ${SUBSTITUTE_CLOSURE_CASES:-a b c d f e/a e/b e/c e/d e/f}; do
  status=0
  timeout "${SUBSTITUTE_CLOSURE_CASE_TIMEOUT:-120}" "${client[@]}" \
    run "$dir/substitutes" "$url" "$root/tests/keys/openpgp" root "$name" \
    > "$dir/case.log" 2>&1 || status=$?
  sed "s|^|  |" "$dir/case.log" >> "$dir/client.log"
  grep -E "^$name: substituted " "$dir/case.log" || true
  if test "$status" -eq 0 && grep -Fqx "$name: pass" "$dir/case.log"; then
    echo "$name: pass"
  else
    echo "$name: FAIL (status $status)"
    failed="$failed $name"
  fi
done
if test -n "$failed"; then
  echo "root-ci substitute-closure: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci substitute-closure: PASS"
