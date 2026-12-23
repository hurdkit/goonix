#!/usr/bin/env bash
# What the daemon says of a failure is the message alone, as C++'s what(): to
# the client, in the build's log and on the daemon's own standard error.  The
# same checks hold for both daemons.
# Usage: error-text.sh [DAEMON] [FIXTURE]
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
. "$root/daemon/test/lib.sh"
daemon=${1:-${GOONIX_TEST_DAEMON:-$root/guix-daemon}}
fixture=${2:-$root/.scratch/hs-error-text}
if test -e "$fixture"; then chmod -R u+rwX "$fixture" 2>/dev/null || true; rm -rf "$fixture"; fi
"$root/daemon/test/differential/prepare-write-fixture.sh" "$fixture"
mkdir -p "$fixture/etc" "$fixture/var/log/guix"
chmod 700 "$fixture/etc"
cp "$root/tests/keys/openpgp/signing-key.sec" "$root/tests/keys/openpgp/signing-key.pub" "$fixture/etc/"
chmod 400 "$fixture/etc/signing-key.sec"
printf '#!/bin/sh\nexec /bin/sh "$@"\n' >"$fixture/shell"
chmod 755 "$fixture/shell"
export NIX_STORE_DIR="$fixture/store" GUIX_DATABASE_DIRECTORY="$fixture/db"
export GUIX_STATE_DIRECTORY="$fixture/var" GUIX_DAEMON_SOCKET="$fixture/var/socket"
export GUIX_LOG_DIRECTORY="$fixture/var/log/guix" GUIX_CONFIGURATION_DIRECTORY="$fixture/etc"
export GOONIX_SHELL_SOURCE="$fixture/shell" GOONIX_ERROR_ROOT="$fixture"
export GOONIX_REAL_GUIX="$root/scripts/guix" GUILE_AUTO_COMPILE=0
while IFS= read -r line; do export "$line"; done < <(
  "$root/pre-inst-env" perl -MEnv -e 'for $v (qw(GUILE_LOAD_PATH GUILE_LOAD_COMPILED_PATH GOONIX_DEEP_SCAN_HELPER)) { print "$v=$ENV{$v}\n" }'
)
# The daemon's helper answers the graph query itself, with what the client
# wrote for the build in hand.
cat >"$fixture/guix" <<'END'
#!/bin/sh
if test "$1 $2" = "substitute --goonix-graph"; then
  read -r request
  cat "$GOONIX_ERROR_ROOT/reply" >&4
  exit 0
fi
exec "$GOONIX_REAL_GUIX" "$@"
END
chmod 755 "$fixture/guix"
export GUIX="$fixture/guix"

# A signature that decodes and does not verify: the refusal is in the words of
# `guix authenticate'.
export GOONIX_BAD_SIGNATURE='(nonsense)' GOONIX_BAD_SIGNATURE_BASE64='KG5vbnNlbnNlKQ=='
GOONIX_REFUSAL=$(printf 'verify %d:%s\n' "${#GOONIX_BAD_SIGNATURE}" "$GOONIX_BAD_SIGNATURE" |
  "$GOONIX_REAL_GUIX" authenticate | sed '1s/^[0-9]* [0-9]*://')
test -n "$GOONIX_REFUSAL"
export GOONIX_REFUSAL

goonix_start_capped "$daemon" --disable-chroot --listen="$GUIX_DAEMON_SOCKET" \
  --substitute-urls=http://127.0.0.1:9 >"$fixture/daemon.log" 2>&1
pid=$GOONIX_TEST_PID
daemon_scope=$GOONIX_TEST_SCOPE
trap 'goonix_stop_capped "$pid" "$daemon_scope"' EXIT
for i in $(seq 1 300); do test -S "$GUIX_DAEMON_SOCKET" && break; kill -0 "$pid"; sleep .05; done
test -S "$GUIX_DAEMON_SOCKET"
failed=0
goonix_run_capped "$root/pre-inst-env" guile --no-auto-compile \
  "$root/daemon/test/differential/error-text.scm" >"$fixture/client.log" 2>&1 || failed=1
grep -a '^PASS \|^FAIL ' "$fixture/client.log" || true
test -s "$fixture/expected" || { cat "$fixture/client.log"; exit 1; }
# The build's log, as the client got it.
while IFS= read -r line; do
  if grep -aqFx -- "$line" "$fixture/client.log"; then
    printf 'PASS log: %s\n' "${line##*: answer refused: }"
  else
    printf 'FAIL log: no line\n  %s\ngot\n' "$line"
    grep -aF 'answer refused' "$fixture/client.log" | sed 's/^/  /' || true
    failed=1
  fi
done <"$fixture/expected"
# The daemon's standard error: C++ says nothing of a failed request, and what
# the Haskell daemon says is the message, not the value that holds it.
if grep -aE 'StoreError|storeError|GoalFailure|goalFailure|InvalidRecordSignature|DatabaseBusy' \
     "$fixture/daemon.log"; then
  echo 'FAIL daemon standard error: a Haskell value'
  failed=1
else
  echo 'PASS daemon standard error: messages only'
fi
test "$failed" = 0 || { echo 'error-text: FAIL'; exit 1; }
echo 'error-text: PASS'
