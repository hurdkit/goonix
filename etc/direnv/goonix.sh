# goonix: enter a Guix flake shell from direnv.
#
# Source this file from direnv's configuration, then put `use goonix` (or
# `use goonix DIRECTORY[#SHELL]`) in .envrc.  Only direnv's own stdlib and
# the `guix` command are needed.

use_goonix() {
  local ref=${1:-.} layout key cache root profile out file directory name temporary
  layout=$(direnv_layout_dir)
  directory=${ref%%#*}

  # The reference and these files decide the shell.  Watch the files as well
  # as hashing them, so direnv knows when to call this function again.
  watch_file flake.scm guix.lock flake.local.scm
  if [[ $directory != . ]]; then
    watch_file "$directory/flake.scm" "$directory/guix.lock" \
      "$directory/flake.local.scm"
  fi
  key=$({
    printf 'goonix environment\0%s\0' "$ref"
    for file in flake.scm guix.lock flake.local.scm; do
      if [[ $directory = . ]]; then
        printf '%s\0' "$file"
        cat -- "$file" 2>/dev/null || true
      else
        printf '%s\0' "$directory/$file"
        cat -- "$directory/$file" 2>/dev/null || true
      fi
      printf '\0'
    done
  } | sha256sum)
  key=${key%% *}
  local reference_key
  reference_key=$(printf '%s' "$ref" | sha256sum)
  reference_key=${reference_key%% *}
  cache=$layout/goonix-$reference_key-$key.env
  root=$layout/goonix-$reference_key-$key

  if [[ -r $cache && -L $root ]]; then
    profile=$(readlink -- "$root") || profile=
    if [[ -n $profile && -d $profile ]]; then
      # The cache was written from this exact root, not merely a profile
      # whose name happens to occur in some output.
      local expected
      printf -v expected 'export GUIX_ENVIRONMENT=%q' "$root"
      if [[ $(head -n 1 -- "$cache") = "$expected" ]]; then
        source "$cache"
        return 0
      fi
    fi
  fi

  log_status "goonix: making the shell of $ref"
  mkdir -p -- "$layout"
  # A Nix caller's store would send goonix's linker wrapper to /nix/store.
  # The flake shell sets NIX_STORE itself; this unset only affects guix.
  if ! out=$(env -u NIX_STORE guix shell "$ref" --root="$root" --search-paths); then
    log_error "goonix: could not make the shell of $ref"
    return 1
  fi
  if [[ ! -L $root ]]; then
    log_error "goonix: '$ref' did not make its profile root '$root'"
    return 1
  fi
  profile=$(readlink -- "$root") || {
    log_error "goonix: could not read the profile root '$root'"
    return 1
  }
  if [[ -z $profile || ! -d $profile ]]; then
    log_error "goonix: the profile of '$ref' does not exist"
    return 1
  fi

  # Entered shells set GUIX_ENVIRONMENT; --search-paths prints no such line.
  # Supply the root that names that same profile.  Reject error text or other
  # output that is not an assignment.  Evaluation still expands the shell
  # forms in values, such as ${PATH:+:}$PATH, exactly as 'use guix' does.
  local assignments=$out line valid=true
  while IFS= read -r line; do
    [[ $line =~ ^(unset\ [a-zA-Z_][a-zA-Z0-9_]*|export\ [a-zA-Z_][a-zA-Z0-9_]*=\".*\")$ ]] || valid=false
  done <<< "$assignments"
  if ! $valid; then
    log_error "goonix: unexpected output from 'guix shell $ref --search-paths'"
    return 1
  fi
  printf -v assignments 'export GUIX_ENVIRONMENT=%q\n%s\n' "$root" "$out"
  if ! ( eval "$assignments" ); then
    log_error "goonix: could not evaluate the environment of '$ref'"
    return 1
  fi

  mkdir -p -- "$layout"
  local temporary=$cache.$$
  if ! printf '%s' "$assignments" > "$temporary"; then
    log_error "goonix: could not write the cached environment"
    return 1
  fi
  mv -f -- "$temporary" "$cache"

  # Only a completed environment may replace older ones of this reference.
  # Other references in the same .envrc keep their roots and caches.
  local old
  for old in "$layout/goonix-$reference_key"-*.env; do
    [[ -e $old && $old != "$cache" ]] && rm -f -- "$old"
  done
  for old in "$layout/goonix-$reference_key"-*; do
    [[ -L $old && $old != "$root" ]] && rm -f -- "$old"
  done
  eval "$assignments"
}
