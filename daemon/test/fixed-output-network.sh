#!/usr/bin/env bash
# Regression: a fixed-output build gets network through the slirp4netns the
# daemon was configured with, with PATH holding no slirp4netns and no
# GUIX_SLIRP4NETNS in the daemon's environment.  The daemon under test must
# therefore have been built with an absolute slirp4netns configured
# (configure's SLIRP4NETNS, carried into Goonix.Config); the job that builds
# it puts a real slirp4netns first in PATH at configure time, exactly as the
# packages do.  Cases:
#   override   - GUIX_SLIRP4NETNS in the daemon env (control; must keep working)
#   configured - no env var, PATH=/nonexistent (the case that counts)
# GOONIX_REAL_SLIRP4NETNS names a real slirp4netns executable; when unset the
# script looks in PATH, /usr/local/bin and the gnu store.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
. "$root/daemon/test/lib.sh"
fixture=${1:-$root/.scratch/fixed-output-network}
daemon=${GOONIX_HS_DAEMON:-$root/guix-daemon}
export GOONIX_TEST_TIMEOUT=${GOONIX_TEST_TIMEOUT:-180}
export GUILE_AUTO_COMPILE=0

slirp_abs=${GOONIX_REAL_SLIRP4NETNS:-}
if test -z "$slirp_abs"; then
  if command -v slirp4netns >/dev/null 2>&1; then
    slirp_abs=$(command -v slirp4netns)
  elif test -x /usr/local/bin/slirp4netns; then
    slirp_abs=/usr/local/bin/slirp4netns
  else
    slirp_abs=$(ls /gnu/store/*-slirp4netns-*/bin/slirp4netns 2>/dev/null | head -n 1 || true)
  fi
fi
test -n "$slirp_abs" && test -x "$slirp_abs" \
  || { echo "fixed-output-network: no real slirp4netns executable found; set GOONIX_REAL_SLIRP4NETNS" >&2; exit 2; }
slirp_abs=$(readlink -f "$slirp_abs")
test -e /dev/net/tun || { echo "fixed-output-network: /dev/net/tun missing; slirp cannot run" >&2; exit 2; }

if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/webroot"
printf 'fixed-output-network probe body\n' > "$fixture/webroot/body.txt"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GOONIX_SERVE_BODY="$fixture/webroot/body.txt"
export GOONIX_SERVE_SIZE=$(wc -c < "$fixture/webroot/body.txt" | tr -d ' ')

pick_port() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
    return
  fi
  for p in $(seq 18241 18299); do
    if ! (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null; then echo $p; return; fi
  done
  return 1
}
port=$(pick_port)
test -n "$port"
export GOONIX_SLIRP_PATH_PORT=$port

cat > "$fixture/serve.sh" <<'EOS'
#!/usr/bin/env bash
while IFS= read -r line; do
  line=${line%$'\r'}
  if test -z "$line"; then break; fi
done
printf 'HTTP/1.0 200 OK\r\nContent-Length: %s\r\nConnection: close\r\n\r\n' "$GOONIX_SERVE_SIZE"
cat "$GOONIX_SERVE_BODY"
EOS
chmod +x "$fixture/serve.sh"

# Preflight: the host-side HTTP leg must serve the body before any daemon
# run, so a broken fixture fails here (exit 2) instead of looking like a
# daemon network failure.  The builder itself only uses bash builtins.
preflight_http() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 5 "http://127.0.0.1:$port/body.txt" > "$fixture/preflight.body" 2> "$fixture/preflight.log" \
      || { echo "fixed-output-network: preflight fetch failed" >&2; cat "$fixture/preflight.log" >&2; cat "$fixture/http.log" >&2 2>/dev/null || true; exit 2; }
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$fixture/preflight.body" "http://127.0.0.1:$port/body.txt" \
      || { echo "fixed-output-network: preflight fetch failed" >&2; exit 2; }
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,urllib.request; sys.stdout.buffer.write(urllib.request.urlopen(sys.argv[1], timeout=5).read())' \
      "http://127.0.0.1:$port/body.txt" > "$fixture/preflight.body" \
      || { echo "fixed-output-network: preflight fetch failed" >&2; exit 2; }
  else
    echo "fixed-output-network: NOTE no host HTTP client for preflight; skipping" >&2
    return 0
  fi
  cmp "$fixture/preflight.body" "$fixture/webroot/body.txt" \
    || { echo "fixed-output-network: preflight body mismatch" >&2; exit 2; }
  echo "fixed-output-network: preflight host fetch OK (port $port)"
}

http_pid=
start_http() {
  if command -v socat >/dev/null 2>&1; then
    socat TCP-LISTEN:$port,reuseaddr,fork EXEC:$fixture/serve.sh > "$fixture/http.log" 2>&1 &
    http_pid=$!
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m http.server "$port" --bind 127.0.0.1 --directory "$fixture/webroot" > "$fixture/http.log" 2>&1 &
    http_pid=$!
  else
    echo "fixed-output-network: neither socat nor python3 to serve the probe body" >&2
    exit 2
  fi
  for i in $(seq 1 100); do kill -0 "$http_pid" 2>/dev/null || break; sleep .05; done
  kill -0 "$http_pid" 2>/dev/null || { cat "$fixture/http.log" >&2; exit 2; }
}

pid=
cleanup() {
  status=$?
  trap - EXIT
  if test -n "$http_pid"; then kill "$http_pid" 2>/dev/null || true; wait "$http_pid" 2>/dev/null || true; fi
  if test -n "$pid"; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  return "$status"
}
trap cleanup EXIT

start_daemon() {
  # $1 = GUIX_SLIRP4NETNS value, empty means unset in the daemon environment.
  rm -f "$GUIX_DAEMON_SOCKET"
  if test -n "$1"; then
    env -i HOME="$HOME" PATH=/nonexistent TMPDIR=/tmp LC_ALL=C.UTF-8 \
      GUIX_SLIRP4NETNS="$1" \
      NIX_STORE_DIR="$NIX_STORE_DIR" GUIX_DATABASE_DIRECTORY="$GUIX_DATABASE_DIRECTORY" \
      GUIX_STATE_DIRECTORY="$GUIX_STATE_DIRECTORY" GUIX_LOG_DIRECTORY="$GUIX_LOG_DIRECTORY" \
      GUIX_CONFIGURATION_DIRECTORY="$GUIX_CONFIGURATION_DIRECTORY" \
      GUIX_DAEMON_SOCKET="$GUIX_DAEMON_SOCKET" \
      GUIX_SANDBOX="$root/guix-sandbox" \
      "$daemon" --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
      > "$fixture/daemon-$2.log" 2>&1 &
  else
    env -i HOME="$HOME" PATH=/nonexistent TMPDIR=/tmp LC_ALL=C.UTF-8 \
      NIX_STORE_DIR="$NIX_STORE_DIR" GUIX_DATABASE_DIRECTORY="$GUIX_DATABASE_DIRECTORY" \
      GUIX_STATE_DIRECTORY="$GUIX_STATE_DIRECTORY" GUIX_LOG_DIRECTORY="$GUIX_LOG_DIRECTORY" \
      GUIX_CONFIGURATION_DIRECTORY="$GUIX_CONFIGURATION_DIRECTORY" \
      GUIX_DAEMON_SOCKET="$GUIX_DAEMON_SOCKET" \
      GUIX_SANDBOX="$root/guix-sandbox" \
      "$daemon" --no-substitutes --no-offload --listen="$GUIX_DAEMON_SOCKET" \
      > "$fixture/daemon-$2.log" 2>&1 &
  fi
  pid=$!
  for i in $(seq 1 6000); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid" 2>/dev/null || break; sleep .01; done
  test -S "$GUIX_DAEMON_SOCKET"
}

run_seed_restore() {
  # The guile-bootstrap builder's inputs (the bootstrap binaries) must come
  # from the seed cache, as in slirp-readiness.sh; a fresh empty store has
  # none of them and their builds fail in the sandbox.
  goonix_run_capped env HOME="$HOME" LC_ALL=C.UTF-8 GUILE_AUTO_COMPILE=0 \
    NIX_STORE_DIR="$NIX_STORE_DIR" GUIX_DATABASE_DIRECTORY="$GUIX_DATABASE_DIRECTORY" \
    GUIX_STATE_DIRECTORY="$GUIX_STATE_DIRECTORY" GUIX_LOG_DIRECTORY="$GUIX_LOG_DIRECTORY" \
    GUIX_CONFIGURATION_DIRECTORY="$GUIX_CONFIGURATION_DIRECTORY" \
    GUIX_DAEMON_SOCKET="$GUIX_DAEMON_SOCKET" \
    "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/seed-restore.scm" \
    > "$fixture/seed-$1.log" 2>&1
  rc=$?
  cat "$fixture/seed-$1.log"
  if test "$rc" -ne 0; then echo "fixed-output-network: seed restore failed rc=$rc" >&2; exit 2; fi
}

run_client() {
  goonix_run_capped env HOME="$HOME" LC_ALL=C.UTF-8 GUILE_AUTO_COMPILE=0 \
    NIX_STORE_DIR="$NIX_STORE_DIR" GUIX_DATABASE_DIRECTORY="$GUIX_DATABASE_DIRECTORY" \
    GUIX_STATE_DIRECTORY="$GUIX_STATE_DIRECTORY" GUIX_LOG_DIRECTORY="$GUIX_LOG_DIRECTORY" \
    GUIX_CONFIGURATION_DIRECTORY="$GUIX_CONFIGURATION_DIRECTORY" \
    GUIX_DAEMON_SOCKET="$GUIX_DAEMON_SOCKET" \
    GOONIX_SLIRP_PATH_PORT="$port" \
    "$root/pre-inst-env" guile --no-auto-compile "$root/daemon/test/fixed-output-network.scm" \
    > "$fixture/client-$1.log" 2>&1
}

label=${2:-configured}
start_http
preflight_http
case "$label" in
  override)
    start_daemon "$slirp_abs" override
    run_seed_restore override
    rc=0; run_client override || rc=$?
    cat "$fixture/client-override.log"
    test "$rc" -eq 0
    grep -F 'fixed-output build reached the host through slirp: PASS' "$fixture/client-override.log"
    echo "fixed-output network via GUIX_SLIRP4NETNS override: PASS"
    ;;
  configured)
    if ! strings "$daemon" 2>/dev/null | grep -qF "$slirp_abs"; then
      echo "fixed-output-network: NOTE daemon binary does not contain configured slirp path $slirp_abs" >&2
    fi
    start_daemon "" configured
    run_seed_restore configured
    rc=0; run_client configured || rc=$?
    cat "$fixture/client-configured.log"
    if test "$rc" -ne 0; then
      echo "fixed-output network via configured slirp4netns: FAIL (client rc=$rc)" >&2
      grep -a 'fixed-output network access disabled' "$fixture/daemon-configured.log" >&2 || true
      exit 1
    fi
    grep -F 'fixed-output build reached the host through slirp: PASS' "$fixture/client-configured.log"
    echo "fixed-output network via configured slirp4netns: PASS"
    ;;
  *)
    echo "unknown case: $label" >&2; exit 2 ;;
esac
