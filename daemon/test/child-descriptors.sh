#!/usr/bin/env bash
# Regression: a program that the daemon starts has the descriptors that are
# made for it and no others.  A build hook lives as long as the request which
# it was started for; one that kept the writing end of another build's log
# left that build without an end.
#
# The lists of descriptors show a difference every time.  The waves at the end
# are a race: without the change a build is left without an end only where a
# hook starts in the moment in which that build's log is open for writing.
#
# Usage: child-descriptors.sh [DAEMON]
set -euo pipefail
shopt -s nullglob
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=$(readlink -f "${1:-${GOONIX_HS_DAEMON:-$root/guix-daemon}}")
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-600}
export GUILE_AUTO_COMPILE=0
clients=${DESCRIPTORS_CLIENTS:-24} waves=${DESCRIPTORS_WAVES:-4}
fixture=$(mktemp -d /tmp/goonix-descriptors-XXXXXX)
pid= scope= others=()
cleanup() {
  status=$?
  trap - EXIT
  touch "$fixture/signal/release" $(seq -f "$fixture/signal/release-%g" 1 "$waves") 2>/dev/null || true
  if test -n "$pid"; then goonix_stop_capped "$pid" "$scope"; fi
  for other in "${others[@]}"; do kill "$other" 2>/dev/null || true; done
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture"
  return "$status"
}
trap cleanup EXIT
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/cache" "$fixture/signal" "$fixture/records"
mkfifo "$fixture/signal/tick"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export XDG_CACHE_HOME="$fixture/cache"
export DESCRIPTORS_SIGNAL="$fixture/signal" DESCRIPTORS_RECORDS="$fixture/records"

# The helper and the bootstrap builder must inspect their own shell.
DESCRIPTORS_LIST=$(cat <<'LIST'
if [[ $OSTYPE == gnu* ]]; then
  list=unavailable
  # Some shells implement /dev/fd internally even without procfs.
  if test /dev/fd/255 -ef "$0"; then
    list=
    # Below a bound of the test, not below the limit on open files: the
    # daemon's helpers keep the raised limit it gave itself, and a system
    # which hands limits through exec starts each of them with it.  The
    # daemon has far fewer than 1,024 descriptors open here.
    for ((fd=0; fd<1024; fd++)); do
      if test -e /dev/fd/$fd && ! test /dev/fd/$fd -ef "$0"; then list="$list $fd"; fi
    done
  fi
else
  list=
  for f in /proc/$$/fd/*; do
    if test -L "$f" && ! test "$f" -ef "$0"; then list="$list ${f##*/}"; fi
  done
fi
LIST
)
export DESCRIPTORS_LIST

# What the daemon starts for guix, its hook among it.
helper=$fixture/guix
{
  echo "#!$(command -v bash)"
  printf '%s\n' "$DESCRIPTORS_LIST"
  cat <<'HELPER'
role=$1
if test "$1" = substitute; then role=$1$2; fi
if [[ $OSTYPE != gnu* ]]; then
  ls -l /proc/$$/fd >"$DESCRIPTORS_RECORDS/ls.$role.$$" 2>/dev/null
fi
echo $list >"$DESCRIPTORS_RECORDS/$role.$$"
case $1 in
  offload) while read -r line; do echo "# decline"; done ;;
  substitute) while read -r line; do echo >&4; done ;;
  authenticate) read -r line; printf '0 1:x'; while read -r line; do :; done ;;
esac
HELPER
} >"$helper"
chmod +x "$helper"

# The daemon asks for a signature only where there is a key; it is the helper
# that would read it.
: >"$fixture/etc/signing-key.sec"
chmod 400 "$fixture/etc/signing-key.sec"

# A descriptor that the daemon is given by who starts it.
exec 9>"$fixture/inherited"
goonix_start_capped "$root/pre-inst-env" env GUIX="$helper" GOONIX_OFFLOAD_PROGRAM="$helper" \
  "$daemon" --discover=yes --chroot-directory="$fixture/signal" \
  --listen="$GUIX_DAEMON_SOCKET" >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID scope=$GOONIX_TEST_SCOPE
exec 9>&-
for i in $(seq 1 2400); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"

client() {
  goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
    "$root/daemon/test/child-descriptors.scm" "$@"
}
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

client hold >"$fixture/hold.log" 2>&1 & others+=($!)
for i in $(seq 1 2400); do
  test -e "$fixture/signal/held" && break
  kill -0 "${others[-1]}" || { cat "$fixture/hold.log"; exit 1; }
  sleep .05
done
test -e "$fixture/signal/held"
client list >"$fixture/list.log" 2>&1 || { fail "the client"; tail -20 "$fixture/list.log"; tail -20 "$fixture/daemon.log"; }
touch "$fixture/signal/release"

expect() { # program descriptors...
  local role=$1 want file got
  shift
  want="$*"
  for file in "$fixture/records/$role".[0-9]*; do
    if test "$(uname -s)" = GNU && grep -qx unavailable "$file"; then
      echo "SKIP: $role descriptor list (shell cannot inspect /dev/fd on the Hurd)"
      return
    fi
    got=$(tr ' ' '\n' <"$file" | sort -n | tr '\n' ' ')
    got=${got% }
    if test "$got" != "$want"; then
      fail "$role has the descriptors $got, not $want"
      sed -n 's/.* \([0-9]* -> .*\)$/    \1/p' "$fixture/records/ls.${file##*/}" 2>/dev/null || true
      return
    fi
  done
  echo "PASS $role has the descriptors $want and no others"
}
# nullglob leaves no word for a program which did not run.
ran() { local files=("$fixture/records/$1".[0-9]*); test ${#files[@]} -gt 0; }
for role in offload substitute--query builder authenticate gc perform-download discover; do
  ran "$role" || { fail "$role did not run"; continue; }
  case $role in
    offload|substitute--query) expect "$role" 0 1 2 4 ;;
    *) expect "$role" 0 1 2 ;;
  esac
done

# Half of the requests go on, and their hooks with them: the builds of the
# other half have to end all the same.
for wave in $(seq 1 "$waves"); do
  client many "$clients" "$wave" >"$fixture/many-$wave.log" 2>&1 & others+=($!)
  many=$!
  built=0
  for i in $(seq 1 1800); do
    files=("$fixture/signal/built-many-$wave-"*)
    built=${#files[@]}
    test "$built" = "$clients" && break
    kill -0 "$many" 2>/dev/null || break
    sleep .05
  done
  if test "$built" != "$clients"; then
    fail "wave $wave: $built of $clients builds ended while other requests and their hooks went on"
    grep -v '^$' "$fixture/many-$wave.log" | tail -5 || true
    break
  fi
  touch "$fixture/signal/release-$wave"
  wait "$many" || { fail "wave $wave: a client"; tail -5 "$fixture/many-$wave.log"; break; }
done
test "$failures" != 0 || echo "PASS $((waves * clients)) builds ended while other requests and their hooks went on"
test "$failures" = 0 || echo "$failures failed"
test "$failures" = 0
