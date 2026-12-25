#!/usr/bin/env bash
# goonix: the read-only operations on a small store made by hand: what the
# Haskell daemon answers and, where CXX_DAEMON names a C++ daemon, that it
# answers the same.
#
# Usage: read-only.sh [OUTDIR]
# HS_DAEMON defaults to the daemon of this tree.  RAW_CLIENT, the client which
# writes the protocol itself, is compiled from the tree if not given.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
hs_daemon=${HS_DAEMON:-$root/guix-daemon}
cxx_daemon=${CXX_DAEMON:-}
out=${1:-$root/.scratch/read-only}
mkdir -p "$out"
raw_client=${RAW_CLIENT:-}
if test -z "$raw_client"; then
  raw_client=$out/raw-client
  ghc -threaded -rtsopts -O0 -XGHC2024 -outputdir "$out/obj" -o "$raw_client" \
    -i"$root/daemon/src" "$root/daemon/test/readonly/RawClient.hs" \
    "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
    "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
    "$root/daemon/test/readonly/connect.c" \
    -lgcrypt -lsqlite3 -lz -lbz2 >"$out/ghc.log" 2>&1 ||
    { cat "$out/ghc.log"; exit 1; }
fi
DAEMON_PID=
cleanup_daemon() {
  if test -n "$DAEMON_PID"; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
    DAEMON_PID=
  fi
}
trap cleanup_daemon EXIT INT TERM
prepare_fixture() {
  target=$1
  if test -e "$target"; then
    chmod -R u+w "$target" 2>/dev/null || true
    rm -rf "$target"
  fi
  "$root/daemon/test/differential/prepare-readonly-fixture.sh" "$target" "$target"
}
run_daemon() {
  name=$1
  daemon=$2
  fixture=$3
  export NIX_STORE_DIR="$fixture/store"
  export GUIX_STATE_DIRECTORY="$fixture/var"
  export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
  export GUIX_DATABASE_PATH="$fixture/db/db.sqlite"
  export GUIX_DATABASE_DIRECTORY="$fixture/db"
  export GUIX_DAEMON_SOCKET="$fixture/var/socket"
  "$daemon" --disable-chroot --allow-aslr \
    --listen="$GUIX_DAEMON_SOCKET" --substitute-urls="file:///tmp/goonix-substitute" \
    > "$out/$name.daemon.log" 2>&1 &
  DAEMON_PID=$!
  export DAEMON_PID
  i=0
  while test ! -S "$GUIX_DAEMON_SOCKET" && test "$i" -lt 600; do
    kill -0 "$DAEMON_PID" 2>/dev/null || break
    sleep .05
    i=$((i + 1))
  done
  test -S "$GUIX_DAEMON_SOCKET" || {
    echo "read-only: $name: the daemon does not listen; it wrote:"
    cat "$out/$name.daemon.log"
    exit 1
  } >&2
}
# Run a client of the daemon, its answer kept as NAME-WHAT.out.
client() { # name what command...
  what=$1-$2
  daemon_log=$out/$1.daemon.log
  shift 2
  "$@" > "$out/$what.out" 2> "$out/$what.err" || {
    echo "read-only: $what failed; its errors:"
    cat "$out/$what.err"
    echo "read-only: the daemon wrote:"
    cat "$daemon_log"
    exit 1
  } >&2
}
# Ask a daemon started on the store of a fixture, and keep the answers, with
# the store's own directories taken out, as NAME-*.norm.
ask() { # name daemon fixture
  run_daemon "$1" "$2" "$3"
  client "$1" raw "$raw_client" "$GUIX_DAEMON_SOCKET" "$NIX_STORE_DIR" "$GUIX_STATE_DIRECTORY"
  client "$1" roots "$root/pre-inst-env" guix gc --list-roots
  client "$1" references "$root/pre-inst-env" guix gc --references "$(cat "$3/query-path")"
  client "$1" requisites "$root/pre-inst-env" guix gc --requisites "$(cat "$3/query-path")"
  client "$1" size "$root/pre-inst-env" guix size "$(cat "$3/query-path")"
  cleanup_daemon
  for command in raw roots references requisites size; do
    sed -e "s#$3/store#STORE#g" -e "s#$3/var#STATE#g" "$out/$1-$command.out" > "$out/$1-$command.norm"
  done
}
foo=STORE/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo
prepare_fixture "$out/b"
ask hs "$hs_daemon" "$out/b"
# What the store was made to hold: foo refers to itself alone, and there are
# roots at the links `direct' and, through another one, `indirect-target'.
lacks() { # expectation file
  echo "read-only: $2 should $1; it holds:"
  cat "$2"
  exit 1
} >&2
for command in references requisites; do
  test "$(cat "$out/hs-$command.norm")" = "$foo" ||
    lacks "be the line $foo alone" "$out/hs-$command.norm"
done
for link in STATE/gcroots/direct STATE/gcroots/indirect-target; do
  grep -qxF "$link" "$out/hs-roots.norm" ||
    lacks "have the line $link" "$out/hs-roots.norm"
done
grep -q "^$foo " "$out/hs-size.norm" ||
  lacks "have a line for $foo" "$out/hs-size.norm"
printf 'read-only answers: PASS\n'
if test -z "$cxx_daemon"; then
  echo "SKIP: comparison with the C++ daemon (CXX_DAEMON is not set)"
  exit 0
fi
prepare_fixture "$out/a"
ask cxx "$cxx_daemon" "$out/a"
same() { # command
  cmp -s "$out/cxx-$1.norm" "$out/hs-$1.norm" || {
    echo "read-only: $1 differs; the C++ daemon's answer:"
    cat "$out/cxx-$1.norm"
    echo "read-only: the Haskell daemon's:"
    cat "$out/hs-$1.norm"
    exit 1
  } >&2
}
for command in roots references requisites size; do
  same "$command"
  printf 'guix %s differential: PASS\n' "$command"
done
same raw
printf 'read-only raw differential: PASS\n'
