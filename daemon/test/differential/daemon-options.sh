#!/usr/bin/env bash
# Regression: the daemon takes its command line as C++ guix-daemon does
# (argp).  Starts each DAEMON with each command line of daemon-options.cases
# and tells what it did: it runs (still running after a while), argp refuses
# the line (status 64), a value is refused (status 1), or it prints its
# version or help and exits 0.  Each must do what the case says C++ does.
# daemon-options-parse.sh checks the same lines in the parser, with the
# settings they give.
#
# Usage: daemon-options.sh FIXTURE DAEMON...
# Runs each daemon without a chroot, as the user who runs this; run it as
# root of a user namespace with build users for the lines with
# --build-users-group as the privileged service passes them.
set -uo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
here="$root/daemon/test/differential"
fixture=${1:?usage: daemon-options.sh FIXTURE DAEMON...}; shift
test $# -gt 0 || { echo "usage: daemon-options.sh FIXTURE DAEMON..."; exit 2; }
cases=${DAEMON_OPTIONS_CASES:-$here/daemon-options.cases}
wait=${DAEMON_OPTIONS_WAIT:-2}
long_wait=${DAEMON_OPTIONS_LONG_WAIT:-30}
failed=0
index=0
# Start the daemon with the line in `arguments' and set `got' to what it did
# within the given time.
ask() { # SECONDS
  local status
  env NIX_STORE_DIR="$f/store" GUIX_DATABASE_DIRECTORY="$f/db" \
    GUIX_STATE_DIRECTORY="$f/var" GUIX_LOG_DIRECTORY="$f/var/log/guix" \
    GUIX_CONFIGURATION_DIRECTORY="$f/etc" XDG_CACHE_HOME="$f/cache" \
    timeout "$1" "$root/pre-inst-env" "$daemon" "${arguments[@]}" \
    > "$f/out" 2> "$f/err" < /dev/null
  status=$?
  case $status in
    124) got=accept;;
    64) got=usage;;
    1) got=value;;
    0) if grep -q '(GNU Guix)' "$f/out"; then got=version; else got=printed; fi;;
    *) got="status $status";;
  esac
}
for daemon in "$@"; do
  index=$((index + 1))
  f=$fixture/$index
  if test -e "$f"; then chmod -R u+rwX "$f" 2>/dev/null || true; rm -rf "$f"; fi
  "$here/prepare-write-fixture.sh" "$f" > /dev/null
  mkdir -p "$f/etc" "$f/cache" "$f/chroot-a" "$f/chroot-b"
  # The C++ daemon has no Haskell modules in it; for it, an expectation
  # may say otherwise after ",c++=" (see daemon-options.cases).
  real=$(readlink -f "$daemon")
  test -x "$(dirname "$real")/.guix-daemon-wrapped" && real=$(dirname "$real")/.guix-daemon-wrapped
  if test "$(grep -ac GoonixziStore "$real")" -eq 0; then cxx=yes; else cxx=; fi
  total=0 wrong=0
  while IFS=$'\t' read -r -a fields; do
    case "${fields[0]:-#}" in '#'*) continue;; esac
    expected=${fields[0]%%,*}
    case "${fields[0]}" in
      *,c++=*) test -n "$cxx" && expected=${fields[0]#*,c++=};;
    esac
    arguments=("${fields[@]:2}")
    arguments=("${arguments[@]//@F@/$f}")
    total=$((total + 1))
    case $expected in help|usage-text) want=printed;; *) want=$expected;; esac
    ask "$wait"
    # A daemon still running after the wait counts as having taken the line,
    # so a refusal which needs longer, as on a loaded machine, reads so too:
    # where something else is expected, ask once more and wait long.  A daemon
    # which does take the line is running then as well.
    if test "$got" = accept && test "$want" != accept; then ask "$long_wait"; fi
    if test "$got" != "$want"; then
      wrong=$((wrong + 1))
      echo "  $(basename "$daemon"): ${arguments[*]}: expected $want, got $got: $(head -c 300 "$f/err" | tr '\n' ' ')"
    fi
  done < "$cases"
  echo "$daemon: $((total - wrong)) of $total command lines taken as C++ takes them"
  test "$wrong" -eq 0 || failed=1
done
if test "$failed" -ne 0; then
  echo "daemon command lines: FAIL"
  exit 1
fi
echo "daemon command lines: PASS"
