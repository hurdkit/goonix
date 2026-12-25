#!/usr/bin/env bash
# goonix: the cases of verify-repair-lock.scm inside the root-ci namespace,
# against the daemon that root-ci-part.sh started there (process DPID):
# namespace root, build users, chroot builds, the bare environment of the CI
# runner and the store at /gnu/store.  Its substituter authenticates the
# substitutes as on a CI machine: /etc/guix is bound, in this mount
# namespace, to a directory whose ACL holds the key the client signs them
# with.  The cases run on the one daemon, sigterm last: it sends SIGTERM
# to the daemon process and then requires it to end, which ends it for the
# rest of root-ci, so this part comes after the others that use it.  A
# daemon that has not ended a minute after its clients are done is killed,
# so that root-ci goes on.
#
# Usage: root-ci-verify-repair-lock.sh WORK ROOT DEV_GLP DEV_GLCP DPID
set -uo pipefail
work=${1:?work}; root=${2:?root}
dev_glp=${3:-}; dev_glcp=${4:-}; dpid=${5:?daemon pid}
dir=$work/verify-repair-lock
mkdir -p "$dir/etc-guix" "$dir/substitutes" "$dir/gate"
{
  printf '(acl (entry '
  cat "$root/tests/keys/openpgp/signing-key.pub"
  printf ' (tag (guix import))))\n'
} > "$dir/etc-guix/acl"
if ! mount --bind "$dir/etc-guix" /etc/guix; then
  echo "root-ci verify-repair-lock: FAIL (cannot bind $dir/etc-guix to /etc/guix)"
  exit 1
fi
client=(env -i LC_ALL=C.UTF-8 PATH=/nonexistent
  GUILE_LOAD_PATH="$root:$dev_glp" GUILE_LOAD_COMPILED_PATH="$root:$dev_glcp"
  GUIX_UNINSTALLED=1
  "$root/guile" --no-auto-compile "$root/daemon/test/differential/verify-repair-lock.scm")
"${client[@]}" serve "$dir/substitutes" "$dir/port" "$dir/gate" > "$dir/server.log" 2>&1 &
server=$!
runner=
trap 'kill $runner "$server" 2>/dev/null; wait "$server" 2>/dev/null; umount /etc/guix 2>/dev/null' EXIT
for i in $(seq 1 600); do test -s "$dir/port" && break; kill -0 "$server" 2>/dev/null || break; sleep .05; done
if ! test -s "$dir/port"; then
  echo "root-ci verify-repair-lock: FAIL (the substitute server did not start)"
  exit 1
fi
url=http://127.0.0.1:$(cat "$dir/port")
# The daemon is a child of root-ci-part.sh, which may not have reaped it yet:
# a zombie has ended.
alive() {
  kill -0 "$1" 2>/dev/null || return 1
  local state
  state=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1)
  test "$state" != Z
}
failed=
# The controls of the post-SIGTERM check need no daemon and no store: the
# fallback rule (only a lost connection falls back, an unexpected exception
# with a correct registry row still fails) and the hash compare, on a
# database of this run.  See verify-repair-lock.scm, controls.
controls_status=0
"${client[@]}" controls "$dir/controls" > "$dir/controls.log" 2>&1 || controls_status=$?
sed "s|^|  |" "$dir/controls.log" >> "$dir/client.log"
grep -E '^  .*: NO$' "$dir/controls.log" || true
if test "$controls_status" -eq 0 && grep -Fqx 'controls: pass' "$dir/controls.log"; then
  echo "controls: pass"
else
  echo "controls: FAIL (status $controls_status)"
  failed="$failed controls"
fi
for name in ${VERIFY_REPAIR_LOCK_CASES:-alone rebuilt unreferred idle concurrent collector sigterm}; do
  status=0
  rm -f "$dir/gate/term" "$dir/gate/termed"
  timeout 240 "${client[@]}" run "$dir/substitutes" "$url" "$root/tests/keys/openpgp" \
    "$dir/gate" root "$name" > "$dir/case.log" 2>&1 &
  runner=$!
  if test "$name" = sigterm; then
    for i in $(seq 1 2400); do test -e "$dir/gate/term" && break; kill -0 "$runner" 2>/dev/null || break; sleep .05; done
    if test -e "$dir/gate/term"; then
      kill -TERM "$dpid"
      echo "  SIGTERM sent to the daemon" >> "$dir/case.log"
      touch "$dir/gate/termed"
    fi
  fi
  wait "$runner" || status=$?
  runner=
  if test "$name" = sigterm; then
    ended=
    for i in $(seq 1 1200); do alive "$dpid" || { ended=yes; break; }; sleep .05; done
    if test -n "$ended"; then
      echo "  the daemon ended after SIGTERM: yes" >> "$dir/case.log"
    else
      echo "  the daemon ended after SIGTERM: NO" >> "$dir/case.log"
      kill -KILL "$dpid" 2>/dev/null
      status=1
    fi
  fi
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
  echo "root-ci verify-repair-lock: FAIL:$failed (see $dir/client.log)"
  exit 1
fi
echo "root-ci verify-repair-lock: PASS"
