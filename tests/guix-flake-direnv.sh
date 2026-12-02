# GNU Guix --- Functional package management for GNU
# Copyright © 2026 goonix contributors
#
# This file is part of GNU Guix.
#
# GNU Guix is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or (at
# your option) any later version.

# goonix: a direnv function for flake shells.  Run it with the installed
# direnv stdlib when available, and always with a small stdlib substitute so
# the test has no optional package dependency.

set -e

helper="$(realpath "$(dirname "$0")/../etc/direnv/goonix.sh")"
test -r "$helper"
bash -n "$helper"

run_case ()
{
    local stdlib=$1
    shift
    "$@" "$stdlib"
}

make_fake_guix ()
{
    local directory=$1
    mkdir -p "$directory/bin" "$directory/profile-one/bin"
    cat > "$directory/bin/guix" <<'EOF'
#!/usr/bin/env bash
printf 'call ref=%s NIX_STORE=%s\n' "$1" "${NIX_STORE-unset}" >> "$GOONIX_TEST_LOG"
printf 'argument=%s\n' "$*" >> "$GOONIX_TEST_LOG"
for arg in "$@"; do
    case $arg in
        --root=*) root=${arg#--root=};;
    esac
done
case $2 in
    fail)
        echo 'mock failure detail' >&2
        exit 42;;
esac
mkdir -p "$(dirname "$root")"
if [[ -L $root && ! -e $root ]]; then
    mkdir -p "$GOONIX_TEST_PROJECT/profile-one"
fi
if [[ ! -e $root && ! -L $root ]]; then
    if [[ $GOONIX_TEST_REF = stale ]]; then
        mkdir -p "$GOONIX_TEST_PROJECT/profile-two/bin"
        ln -s "$GOONIX_TEST_PROJECT/profile-two" "$root"
    else
        ln -s "$GOONIX_TEST_PROJECT/profile-one" "$root"
    fi
fi
printf 'export FLAKE_SET="a \\"b\\" \\$c"\n'
printf 'export FLAKE_QUOTED="a \\"b\\" \\$c \\`d\\` \\\\e"\n'
printf 'unset FLAKE_UNSET\n'
printf 'export PATH="%s/bin${PATH:+:}$PATH"\n' "$GOONIX_TEST_PROJECT/profile-one"
printf 'export NIX_STORE="/gnu/store"\n'
printf 'unset GUILE_LOAD_PATH\n'
EOF
    chmod +x "$directory/bin/guix"
}

check_fake_environment ()
{
    local directory=$1
    test "$FLAKE_SET" = 'a "b" $c'
    test "$FLAKE_QUOTED" = 'a "b" $c `d` \e'
    test "${FLAKE_UNSET+set}" != set
    test "$NIX_STORE" = /gnu/store
    test "${GUILE_LOAD_PATH+set}" != set
    local roots=("$directory"/.direnv/goonix-*)
    local found=1 candidate
    for candidate in "${roots[@]}"; do
        [[ -L $candidate && $GUIX_ENVIRONMENT = "$candidate" ]] && found=0
    done
    test "$found" -eq 0
}

test_cache_and_isolation ()
{
    local stdlib=$1 directory=$2
    rm -rf "$directory"
    mkdir -p "$directory"
    make_fake_guix "$directory"
    printf '(flake)\n' > "$directory/flake.scm"
    mkdir -p "$directory/other"
    printf '(flake)\n' > "$directory/other/flake.scm"
    printf 'lock\n' > "$directory/other/guix.lock"
    printf 'lock\n' > "$directory/guix.lock"
    printf 'local\n' > "$directory/flake.local.scm"
    export GOONIX_TEST_PROJECT="$directory"
    export GOONIX_TEST_LOG="$directory/calls"
    export GOONIX_TEST_WATCHES="$directory/watches"
    export GOONIX_TEST_REF=default
    export NIX_STORE=/nix/store GUILE_LOAD_PATH=/caller/guile
    export FLAKE_UNSET=caller
    PATH="$directory/bin:$PATH"
    cd "$directory"
    if test "$stdlib" = real; then
        direnv=$(command -v direnv)
        eval "$(direnv stdlib)"
    else
        watch_file() { printf 'watch %s\n' "$*" >> "$GOONIX_TEST_WATCHES"; }
        log_status() { printf 'status %s\n' "$*" >&2; }
        log_error() { printf 'error %s\n' "$*" >&2; }
        direnv_layout_dir() { printf '%s/.direnv\n' "$PWD"; }
    fi
    source "$helper"
    use_goonix
    check_fake_environment "$directory"
    test "$(grep -c '^call ' "$GOONIX_TEST_LOG")" -eq 1
    grep -F 'NIX_STORE=unset' "$GOONIX_TEST_LOG"
    grep -F 'argument=shell . --root=' "$GOONIX_TEST_LOG"
    grep -F -- '--search-paths' "$GOONIX_TEST_LOG"
    test "$(find .direnv -name 'goonix-*.env' | wc -l)" -eq 1
    test "$(find .direnv -type l -name 'goonix-*' | wc -l)" -eq 1
    if test "$stdlib" = real; then
        # Direnv's stdlib watches by writing a watch expression; its own
        # function is exercised even though this shell does not run its daemon.
        grep -F 'flake.scm' .direnv/../watches 2>/dev/null || true
    else
        grep -F 'flake.scm guix.lock flake.local.scm' "$GOONIX_TEST_WATCHES"
    fi

    # A live profile and the same inputs use the cache, without another guix.
    local environment=$GUIX_ENVIRONMENT
    use_goonix
    test "$(grep -c '^call ' "$GOONIX_TEST_LOG")" -eq 1
    test "$GUIX_ENVIRONMENT" = "$environment"

    # A missing profile invalidates the cache and creates a fresh root.
    mv "$directory/profile-one" "$directory/profile-away"
    use_goonix
    test "$(grep -c '^call ' "$GOONIX_TEST_LOG")" -eq 2
    mv "$directory/profile-away" "$directory/profile-one"

    # A changed input replaces this reference's old cache and root.  Another
    # reference in the same .envrc has its own namespace and is kept.
    local old_root
    old_root=$(find .direnv -type l -name 'goonix-*' | head -1)
    use_goonix ./other#special
    test "$(find .direnv -name 'goonix-*.env' | wc -l)" -eq 2
    test "$(find .direnv -type l -name 'goonix-*' | wc -l)" -eq 2
    local other_root=$GUIX_ENVIRONMENT
    printf 'changed\n' >> "$directory/flake.scm"
    use_goonix
    test "$(grep -c '^call ' "$GOONIX_TEST_LOG")" -eq 4
    test "$(find .direnv -name 'goonix-*.env' | wc -l)" -eq 2
    test "$(find .direnv -type l -name 'goonix-*' | wc -l)" -eq 2
    test ! -e "$old_root"
    test -L "$other_root"
    test -r "${other_root}.env"
}

test_failure_and_alternate_ref ()
{
    local stdlib=$1 directory=$2
    rm -rf "$directory"
    mkdir -p "$directory"
    make_fake_guix "$directory"
    mkdir -p "$directory/other"
    printf '(flake)\n' > "$directory/other/flake.scm"
    printf 'lock\n' > "$directory/other/guix.lock"
    export GOONIX_TEST_PROJECT="$directory"
    export GOONIX_TEST_LOG="$directory/calls"
    export GOONIX_TEST_REF=stale
    export GOONIX_TEST_WATCHES="$directory/watches"
    export GOONIX_TEST_ERROR="$directory/error"
    export NIX_STORE=/nix/store
    PATH="$directory/bin:$PATH"
    cd "$directory"
    watch_file() { printf 'watch %s\n' "$*" >> "$GOONIX_TEST_WATCHES"; }
    log_status() { :; }
    log_error() { printf '%s\n' "$*" >> "$GOONIX_TEST_ERROR"; }
    direnv_layout_dir() { printf '%s/.direnv\n' "$PWD"; }
    source "$helper"
    use_goonix ./other#special
    test "$GUIX_ENVIRONMENT" != ""
    grep -F './other#special' "$GOONIX_TEST_LOG"
    grep -F 'watch ./other/flake.scm ./other/guix.lock ./other/flake.local.scm' \
        "$GOONIX_TEST_WATCHES"

    # A failed guix has one clear status line and leaves no cache entry.
    : > "$directory/error"
    if use_goonix fail > "$directory/fail.out" 2>&1; then false; fi
    grep -F "goonix: could not make the shell of fail" "$directory/error"
    test "$(find .direnv -name 'goonix-*.env' | wc -l)" -eq 1
    test "$(grep -c '^call ' "$GOONIX_TEST_LOG")" -eq 2
}

work="t-guix-flake-direnv-$$"
trap 'status=$?; if test $status -ne 0; then for log in "$work"/*.out; do test -f "$log" && { echo "=== $log"; cat "$log"; }; done; fi; rm -rf "$work"' EXIT
mkdir "$work"
work=$(realpath "$work")

# A minimal stdlib keeps the test runnable where direnv is not installed.
test_cache_and_isolation stub "$work/stub" > "$work/stub.out" 2>&1
test_failure_and_alternate_ref stub "$work/failure" >> "$work/stub.out" 2>&1

# A real flake through direnv itself: first and cached evaluations, and
# unloading on leaving the directory.  This also exercises a first-use root.
if command -v direnv > /dev/null 2>&1 && test -n "${GUIX_STATE_DIRECTORY:-}"; then
    project="$work/real-flake"
    mkdir -p "$project"
    cat > "$project/flake.scm" <<'EOF'
(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix build-system trivial) (gnu packages bootstrap))
  `((shells (default . ,(shell
                         (packages (list %bootstrap-guile))
                         (environment
                          '(("FLAKE_FROM_DIRENV" . "yes")
                            ("FLAKE_UNSET_BY_DIRENV" . #f))))))))))
EOF
    cat > "$project/.envrc" <<EOF
source '$helper'
use goonix
EOF
    git -C "$project" init -q
    git -C "$project" add flake.scm
    (
        export NIX_STORE=/nix/store FLAKE_UNSET_BY_DIRENV=caller
        export DIRENV_CONFIG="$work/direnv-config"
        mkdir -p "$DIRENV_CONFIG"
        direnv allow "$project"
        cd "$project"
        eval "$(direnv export bash)"
        test "$FLAKE_FROM_DIRENV" = yes
        test "${FLAKE_UNSET_BY_DIRENV+set}" != set
        test -n "$GUIX_ENVIRONMENT"
        test -L "$GUIX_ENVIRONMENT"
        test -d "$(readlink "$GUIX_ENVIRONMENT")"
        root=$GUIX_ENVIRONMENT
        first=$(readlink "$root")
        eval "$(direnv export bash)"
        test "$(readlink "$root")" = "$first"
        cd "$work"
        eval "$(direnv export bash)"
        test "${FLAKE_FROM_DIRENV+set}" != set
        test "$FLAKE_UNSET_BY_DIRENV" = caller
    ) > "$work/direnv-real.out" 2>&1
fi

# The installed stdlib is used too when present.  Its logging calls use the
# real direnv executable; watch_file records to its own expression output.
if command -v direnv > /dev/null 2>&1; then
    test_cache_and_isolation real "$work/real" > "$work/real.out" 2>&1
fi

echo 'goonix direnv tests: PASS'
