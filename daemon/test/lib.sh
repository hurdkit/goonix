#!/usr/bin/env bash
# A unix socket address holds 107 bytes, and most tests put the daemon's socket
# under the build tree, in .scratch: the tree's path may be up to 56 bytes long.
#
goonix_memory_workloads() {
  # The Hurd reports current RSS, but neither a high-water mark nor a way
  # to reset it. Exercise both sizes and require the original daemon to live.
  local workload=$1 launcher=$2 child size
  child=$(pgrep -P "$launcher") || return 1
  [[ $child =~ ^[0-9]+$ ]] || return 1
  shift 2
  for size in "$@"; do
    "$workload" "$size" || return 1
    kill -0 "$child" || return 1
    printf '%s MiB completed, daemon %s alive\n' "$size" "$child"
  done
  echo 'PASS both output sizes and registrations checked with the same live daemon'
  echo 'SKIP: peak growth (no VmHWM or clear_refs on the Hurd)'
}

# A local repair request needs the peer uid. Fail on any probe error
# other than an explicit refusal of the socket option.
goonix_peer_credentials() {
  local dir
  dir=$(mktemp -d "${TMPDIR:-/tmp}/goonix-peer.XXXXXX") || return 1
  "${CC:-cc}" -o "$dir/probe" "$root/daemon/test/peer-credentials.c" || return 1
  local rc=0
  "$dir/probe" "$@" || rc=$?
  rm -f "$dir/probe"
  rmdir "$dir"
  return "$rc"
}

# The installed sandbox helper explicitly refuses every plan on systems
# without namespace support. A missing or broken helper is not a skip.
goonix_no_sandbox() {
  local answer rc=0
  answer=$("$root/guix-sandbox" --parse-plan /dev/null 2>&1) || rc=$?
  [[ $rc == 1 && $answer == 'guix-sandbox: sandboxing is not supported on this platform' ]]
}

# Run each daemon and test client in its own memory-capped, time-limited scope.
goonix_run_capped() {
  local limit=${GOONIX_TEST_TIMEOUT:-900}
  if command -v systemd-run >/dev/null 2>&1 && \
      systemd-run --user --scope --quiet -p MemoryMax=2G -p MemorySwapMax=0 -- true >/dev/null 2>&1; then
    systemd-run --user --scope --quiet -p MemoryMax=2G -p MemorySwapMax=0 -- timeout "$limit" "$@"
  else
    printf 'goonix test: systemd-run unavailable; using timeout alone\n' >&2
    timeout "$limit" "$@"
  fi
}

goonix_start_capped() {
  local -a options=()
  if [[ $1 == --verbose ]]; then options+=(--verbose); shift; fi
  # Use a background function, so the scope name is retained by the caller.
  local name="goonix-test-$$-${RANDOM}-${RANDOM}"
  local limit=${GOONIX_TEST_TIMEOUT:-900}
  GOONIX_TEST_SCOPE=
  if command -v systemd-run >/dev/null 2>&1 && \
      systemd-run --user --scope --quiet -p MemoryMax=2G -p MemorySwapMax=0 -- true >/dev/null 2>&1; then
    GOONIX_TEST_SCOPE="$name.scope"
    systemd-run --user --scope --quiet --unit="$name" -p MemoryMax=2G -p MemorySwapMax=0 -- timeout "${options[@]}" "$limit" "$@" &
  else
    printf 'goonix test: systemd-run unavailable; using timeout alone\n' >&2
    timeout "${options[@]}" "$limit" "$@" &
  fi
  GOONIX_TEST_PID=$!
}

goonix_stop_capped() {
  local launcher=${1:-} scope=${2:-}
  if test -n "$scope"; then
    systemctl --user stop "$scope" 2>/dev/null || true
    for i in $(seq 1 300); do
      systemctl --user is-active --quiet "$scope" || break
      sleep .01
    done
  fi
  kill "$launcher" 2>/dev/null || true
  GOONIX_TEST_STATUS=0
  wait "$launcher" 2>/dev/null || GOONIX_TEST_STATUS=$?
}

# goonix_require_compiled TREE
#
# Fail when a module which the tree's Makefile compiles has no .go file, or one
# older than its source.  A test which starts Guile with --no-auto-compile
# would silently interpret such a module, which is not what a built tree does:
# interpreted, the 'oniguruma' macro of (gnu packages textutils) ends up as an
# input of jq.  The list comes from make itself, because MODULES is assembled in
# more than one file and MODULES_NOT_COMPILED is excluded.
goonix_require_compiled() {
  local tree=$1 listing go scm total=0
  local missing=() stale=()
  listing=$(cd "$tree" && make --eval='goonix-print-gobjects:;@printf "%s\n" $(GOBJECTS)' \
              -o Makefile goonix-print-gobjects 2>/dev/null) || listing=
  if test -z "$listing"; then
    echo 'PRECONDITION FAILED: cannot read GOBJECTS from make; is the tree configured?' >&2
    return 1
  fi
  while IFS= read -r go; do
    case "$go" in *.go) ;; *) continue ;; esac
    scm=${go%.go}.scm
    total=$((total + 1))
    if test ! -f "$tree/$go"; then
      # A generated module without its source is not one of this tree.
      if test -f "$tree/$scm"; then missing+=("$go"); fi
    elif test -f "$tree/$scm" && test "$tree/$scm" -nt "$tree/$go"; then
      stale+=("$go")
    fi
  done <<< "$listing"
  if test ${#missing[@]} -gt 0 || test ${#stale[@]} -gt 0; then
    {
      echo 'PRECONDITION FAILED: the tree is not fully compiled; run make.'
      echo "  modules make compiles: $total"
      echo "  missing .go: ${#missing[@]}   older than its source: ${#stale[@]}"
      printf '    %s\n' "${missing[@]:0:5}" "${stale[@]:0:5}"
    } >&2
    return 1
  fi
  echo "PRECONDITION OK: $total compiled modules, none missing or stale"
}
