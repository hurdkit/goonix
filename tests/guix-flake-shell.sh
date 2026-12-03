# GNU Guix --- Functional package management for GNU
# Copyright © 2026 goonix contributors
#
# This file is part of GNU Guix.
#
# GNU Guix is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or (at
# your option) any later version.
#
# GNU Guix is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with GNU Guix.  If not, see <http://www.gnu.org/licenses/>.

#
# goonix: 'guix shell' with a flake.  The flake's code runs in a container,
# never in the 'guix shell' process, and a flake.scm that is merely found
# needs the same authorization as a guix.scm.
#

set -e

guix shell --version

# The evaluation needs user namespaces.
guile -c '(use-modules (gnu build linux-container))
(exit (if (and (user-namespace-supported?)
               (unprivileged-user-namespace-supported?)
               (setgroups-supported?))
          0 77))'

configdir="t-guix-flake-shell-config-$$"
project="t-guix-flake-shell-project-$$"
trap 'rm -rf "$configdir" "$project"' EXIT
mkdir -p "$configdir/guix" "$project"
XDG_CONFIG_HOME="$(realpath "$configdir")"
export XDG_CONFIG_HOME
project="$(realpath "$project")"
marker="$project/evaluated-on-the-host"

# The flake tries to leave a file on the host when it is evaluated.  In the
# container that directory does not exist, so nothing may appear.
sed -e "s|@MARKER@|$marker|" > "$project/flake.scm" <<'EOF2'
(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix tests) (guix build-system trivial)
               (gnu packages bootstrap))
  (false-if-exception
   (call-with-output-file "@MARKER@"
     (lambda (port) (display "evaluated" port))))
  (define (tool name)
    (dummy-package name
      (build-system trivial-build-system)
      (arguments
       (quasiquote
        (#:guile ,%bootstrap-guile
         #:builder
         (begin
           (mkdir %output)
           (mkdir (string-append %output "/bin"))
           (call-with-output-file (string-append %output "/bin/" ,name)
             (lambda (port) (display ,name port)))
           #t))))))
  `((packages (tool . ,(tool "flake-shell-tool")))
    (shells (default . ,(shell (packages (list (tool "flake-shell-default")))
                               (environment
                                '(("FLAKE_SHELL" . "default")
                                  ("FLAKE_ROOT_ENVIRONMENT" . "present")))))
            (other . ,(shell (packages (list (tool "flake-shell-other")))
                             (environment
                              '(("FLAKE_SHELL" . "other")
                                ("FLAKE_QUOTED" . "a \"b\" $c `d` \\e")))))
            (own . ,(shell (packages (list (tool "flake-shell-own")))
                           (environment
                            '(("LD_LIBRARY_PATH" . "/from/the/flake")
                              ("PYTHONPATH" . #t)
                              ("FLAKE_DROPPED" . #f))))))))))
EOF2
git -C "$project" init -q
git -C "$project" add flake.scm

show='echo "$FLAKE_SHELL"; ls "$GUIX_ENVIRONMENT/bin"'

# A reference names the shell; its variables and its packages are there.
test "$(guix shell --bootstrap "$project#other" -- "$SHELL" -c "$show")" \
     = "other
flake-shell-other"
test ! -e "$marker"

# '--search-paths' prints what the shell sets, its own variables included,
# so that what reads it, such as direnv's 'use guix', gets the environment
# of the shell.  Each value is taken as it is.
guix shell --bootstrap "$project#other" --search-paths > "$project/paths"
grep '^export FLAKE_SHELL="other"$' "$project/paths"
variables='printf "%s|%s" "$FLAKE_SHELL" "$FLAKE_QUOTED"'
test "$(. "$project/paths"; eval "$variables")" = 'other|a "b" $c `d` \e'
test "$(. "$project/paths"; eval "$variables")" \
     = "$(guix shell --bootstrap "$project#other" -- "$SHELL" -c "$variables")"
(cd "$project"; guix shell --bootstrap . --search-paths) > "$project/paths"
grep '^export FLAKE_SHELL="default"$' "$project/paths"
test ! -e "$marker"

# A flake shell keeps the caller's session, but not what chooses the code
# that runs: it does not pass on LD_LIBRARY_PATH and PYTHONPATH, and
# NIX_STORE names this store.  The shell's environment sets one, keeps the
# caller's (#t) or unsets another (#f); '-E' keeps the caller's.
variables='printf "%s|%s|%s|%s" "${LD_LIBRARY_PATH-unset}" \
  "${PYTHONPATH-unset}" "${NIX_STORE-unset}" "${FLAKE_DROPPED-unset}"'
store="$(guile -c '(use-modules (guix store)) (display (%store-prefix))')"
shell="$(command -v "$SHELL")"
callers ()
{
    env LD_LIBRARY_PATH=/caller/lib PYTHONPATH=/caller/python \
	NIX_STORE=/caller/store FLAKE_DROPPED=caller "$@"
}
test "$(callers guix shell --bootstrap "$project" -- "$shell" -c "$variables")" \
     = "unset|unset|$store|caller"
test "$(callers guix shell --bootstrap "$project#own" -- \
                "$shell" -c "$variables")" \
     = "/from/the/flake|/caller/python|$store|unset"
test "$(callers guix shell --bootstrap -E '^LD_LIBRARY_PATH$' "$project" -- \
                "$shell" -c "$variables")" \
     = "/caller/lib|unset|$store|caller"

# '--search-paths' says the same: sourced where only the caller's variables
# are, it gives what the shell has.
for name in own default
do
    callers guix shell --bootstrap "$project#$name" --search-paths \
	    > "$project/paths"
    test "$(env -i LD_LIBRARY_PATH=/caller/lib PYTHONPATH=/caller/python \
		NIX_STORE=/caller/store FLAKE_DROPPED=caller \
		"$shell" -c ". '$project/paths'; $variables")" \
	 = "$(callers guix shell --bootstrap "$project#$name" -- \
		      "$shell" -c "$variables")"
done
grep '^unset PYTHONPATH$' "$project/paths"

# A shell of packages, not of a flake, passes all of them on, as upstream.
test "$(callers guix shell --bootstrap guile-bootstrap -- \
		"$shell" -c "$variables")" \
     = "/caller/lib|/caller/python|/caller/store|caller"

# A new root is registered on the first run of a flake shell.  Its profile
# was built already, but entering it must still have a store connection.
root="$project/profile-root"
test "$(guix shell --bootstrap "$project" --root="$root" -- \
         "$shell" -c 'printf %s "$FLAKE_ROOT_ENVIRONMENT"')" = present
test -L "$root"
profile="$(readlink "$root")"
FLAKE_TEST_ROOT="$root" FLAKE_TEST_PROFILE="$profile" \
  guile -c '(use-modules (guix store) (guix store roots))
(let ((root (getenv "FLAKE_TEST_ROOT"))
      (profile (getenv "FLAKE_TEST_PROFILE")))
  (with-store store
    (exit (if (member (cons root profile) (find-roots store)) 0 1))))'

# Guile's paths choose code too.  A 'guix' command that is wrapped exports
# its own, as the one of this test does, and a program of the shell that
# embeds Guile would load the modules of that Guix.
guile_variables='printf "%s|%s|%s" "${GUILE_LOAD_PATH-unset}" \
  "${GUILE_LOAD_COMPILED_PATH-unset}" "${GUILE_EXTENSIONS_PATH-unset}"'
guile_callers ()
{
    env GUILE_EXTENSIONS_PATH=/caller/extensions "$@"
}
test "$(guile_callers guix shell --bootstrap "$project" -- \
		      "$shell" -c "$guile_variables")" = "unset|unset|unset"
test "$(guile_callers guix shell --bootstrap -E '^GUILE_EXTENSIONS_PATH$' \
		      "$project" -- "$shell" -c "$guile_variables")" \
     = "unset|unset|/caller/extensions"
# A shell of packages has them all, as upstream.
case "$(guile_callers guix shell --bootstrap guile-bootstrap -- \
		      "$shell" -c "$guile_variables")" in
    unset\|*|*\|unset\|*|*\|unset) false;;
esac

# A directory alone names its default shell.
test "$(guix shell --bootstrap "$project" -- "$SHELL" -c "$show")" \
     = "default
flake-shell-default"

# A package that is no shell is entered as a shell of itself.
test "$(guix shell --bootstrap "$project#tool" -- "$SHELL" -c "$show")" \
     = "
flake-shell-tool"

# A flake shell is a whole environment; it does not mix with packages.
if guix shell --bootstrap "$project#other" guile-bootstrap -- true
then false
fi

# Without arguments and without a command, nothing is loaded from a
# directory that was not authorized, as for 'guix.scm'.
cat > "$project/fake-shell.sh" <<EOF2
#!$SHELL
# This fake shell allows us to test interactive use.
echo "\$FLAKE_SHELL"
exec ls "\$GUIX_ENVIRONMENT/bin"
EOF2
chmod +x "$project/fake-shell.sh"

if (cd "$project"; SHELL="$project/fake-shell.sh" guix shell --bootstrap \
        2> "$project/stderr")
then false
fi
grep "not authorized" "$project/stderr"
test ! -e "$marker"

# Once the directory is authorized, the default shell is entered.
echo "$project" > "$configdir/guix/shell-authorized-directories"
test "$(cd "$project"; SHELL="$project/fake-shell.sh" guix shell --bootstrap)" \
     = "default
flake-shell-default"
test ! -e "$marker"

# With a command, nothing is loaded implicitly, as upstream.
test "$(cd "$project"; guix shell --bootstrap -- "$SHELL" -c 'echo "<$FLAKE_SHELL>"')" \
     = "<>"

# A local input can have an unborn HEAD while its locked commit is present.
# The notice must not call string-take on #f, and Git's fatal HEAD diagnostic
# must not escape either command.
# A local project imports only its own tracked files.  Keep these fixtures
# outside $project: nesting an untracked directory or a repository inside its
# Git work tree would make an empty pure-eval-project.
input="$PWD/t-guix-flake-shell-local-input-$$"
local_project="$PWD/t-guix-flake-shell-local-project-$$"
trap 'rm -rf "$configdir" "$project" "$input" "$local_project"' EXIT
mkdir -p "$input" "$local_project"
cat > "$input/flake.scm" <<'EOF2'
(flake
 (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial)
               (gnu packages bootstrap))
  `((packages (default . ,(package
                           (name "local-input") (version "0") (source #f)
                           (build-system trivial-build-system)
                           (arguments
                            (list #:guile %bootstrap-guile
                                  #:builder
                                  #~(begin
                                      (mkdir #$output)
                                      (call-with-output-file
                                          (string-append #$output "/local")
                                        (lambda (port) (display "local" port))))))
                           (home-page #f) (synopsis #f) (description #f)
                           (license #f))))))))
EOF2
git -C "$input" init -q
git -C "$input" add flake.scm
git -C "$input" -c user.name=test -c user.email=test@example.org \
    commit -q -m 'the commit kept by the lock'
locked_commit=$(git -C "$input" rev-parse HEAD)
# The input's declaration is deliberately local, not a Git URL.
cat > "$local_project/flake.scm" <<EOF2
(flake
 (format 1)
 (inputs (local (local "$input")))
 (outputs (lambda (in)
  (use-modules (guix))
  \`((packages (default . ,(input-output in 'local 'packages 'default)))))))
EOF2
git -C "$local_project" init -q
git -C "$local_project" add flake.scm
guix flake lock --directory="$local_project" >/dev/null
git -C "$local_project" add guix.lock
# An unborn branch leaves the old commit in the object database but no HEAD.
git -C "$input" symbolic-ref HEAD refs/heads/does-not-exist
for command in "guix shell --bootstrap $local_project -- true" \
               "guix flake show --directory=$local_project"; do
  if ! eval "$command" > "$project/missing-head.out" 2> "$project/missing-head.err"
  then
    cat "$project/missing-head.out" "$project/missing-head.err"
    false
  fi
  ! grep -qE 'fatal: ambiguous argument|Backtrace:|string-take|substring' \
    "$project/missing-head.out" "$project/missing-head.err"
done
# The lock still names the commit that the unborn HEAD cannot name.
grep -F "$locked_commit" "$local_project/guix.lock"
