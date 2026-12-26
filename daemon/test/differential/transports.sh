#!/usr/bin/env bash
# goonix: TCP and systemd-style socket activation checks, unprivileged only.
#
# Usage: transports.sh [FIXTURE] [OUTDIR]
# HS_DAEMON defaults to the daemon of this tree.  ACTIVATION_PROBE, which
# passes a listening socket to the daemon, is compiled from the tree if not
# given.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
out=${2:-$root/.scratch/transports}
mkdir -p "$out"
fixture=${1:-}
if test -z "$fixture"; then
  fixture=$out/fixture
  if test -e "$fixture"; then chmod -R u+w "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
fi
if test ! -f "$fixture/query-path"; then
  mkdir -p "$(dirname "$fixture")"
  "$root/daemon/test/differential/prepare-readonly-fixture.sh" "$fixture" "$fixture"
fi
daemon=${HS_DAEMON:-$root/guix-daemon}
activation=${ACTIVATION_PROBE:-}
if test -z "$activation"; then
  activation=$out/activation-probe
  ghc -threaded -rtsopts -O0 -XGHC2024 -outputdir "$out/obj" -o "$activation" \
    "$root/daemon/test/readonly/Activate.hs" "$root/daemon/cbits/sockets.c" \
    >"$out/ghc.log" 2>&1 ||
    { cat "$out/ghc.log"; exit 1; }
fi
export NIX_STORE_DIR="$fixture/store"
export GUIX_DATABASE_PATH="$fixture/db/db.sqlite"
export GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix"
# A port which the kernel says is free now.
free_port() {
  "$root/pre-inst-env" guile --no-auto-compile -c '
(let ((s (socket PF_INET SOCK_STREAM 0)))
  (bind s AF_INET INADDR_LOOPBACK 0)
  (display (sockaddr:port (getsockname s))))'
}
query=$(cat "$fixture/query-path")
pid=
trap 'test -z "$pid" || kill "$pid" 2>/dev/null || true' EXIT
tcp=
for attempt in 1 2 3 4 5; do
  port=$(free_port)
  export GUIX_DAEMON_SOCKET="guix://127.0.0.1:$port"
  "$daemon" --disable-chroot --listen="127.0.0.1:$port" \
    --substitute-urls=file:///tmp/goonix-substitute > "$out/tcp.log" 2>&1 &
  pid=$!
  for i in $(seq 1 600); do
    (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep .05
  done
  # Only a daemon on this fixture's store knows the path, so the right answer
  # is that of the daemon started here.
  if timeout 60 "$root/pre-inst-env" guix gc --references "$query" \
       > "$out/tcp.out" 2> "$out/tcp.err" && grep -qxF "$query" "$out/tcp.out"; then
    tcp=yes
    break
  fi
  # Where another process took the port first, the daemon could not bind and
  # ends; a daemon which is still there answered wrongly.
  sleep 1
  kill -0 "$pid" 2>/dev/null && break
  pid=
done
if test -z "$tcp"; then
  echo "TCP: FAIL (attempt $attempt, port $port)" >&2
  cat "$out/tcp.log" "$out/tcp.err" >&2
  exit 1
fi
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
trap - EXIT
# A socket address holds 107 bytes and a build tree may lie anywhere, so this
# socket is in a short directory of its own.
base=${TMPDIR:-/tmp}
test "${#base}" -le 60 || base=/tmp
sockets=$(mktemp -d "$base/gs.XXXXXX")
trap 'rm -rf -- "$sockets"' EXIT
export GUIX_DAEMON_SOCKET="$sockets/activated-test-socket"
rm -f "$out/activation.out"
activation_fails() {
  echo "socket activation: FAIL ($1)" >&2
  cat "$out/activation.log" >&2
  test ! -f "$out/activation.out" || cat "$out/activation.out" >&2
  exit 1
}
"$activation" "$GUIX_DAEMON_SOCKET" "$daemon" "$NIX_STORE_DIR" "$GUIX_DATABASE_PATH" > "$out/activation.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -rf -- "$sockets"' EXIT
for i in $(seq 1 600); do
  test -S "$GUIX_DAEMON_SOCKET" && break
  kill -0 "$pid" 2>/dev/null || break
  sleep .05
done
test -S "$GUIX_DAEMON_SOCKET" || activation_fails 'no socket'
kill -0 "$pid" 2>/dev/null || activation_fails 'the daemon ended'
"$root/pre-inst-env" guix gc --references "$query" > "$out/activation.out" ||
  activation_fails 'the query failed'
grep -qxF "$query" "$out/activation.out" ||
  activation_fails "the answer does not name $query"
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
trap - EXIT
rm -rf -- "$sockets"
printf 'TCP: PASS\nsocket activation: PASS\n'
