#!/bin/sh
# Report a missing input of a derivation.  For the ordering tests, return
# the two items in reverse order, with repeated, unsorted references.
case "$1" in
  authenticate) exec guix "$@" ;;
  gc) test "$2" = --list-busy; exit $? ;;
  substitute) test "$2" = --query || exit 1 ;;
  *) exit 1 ;;
esac
while read -r command first second; do
  printf '%s %s %s\n' "$command" "$first" "$second" >> "${0%/*}/queries"
  case "$first" in
    *-with-ref.drv) printf '%s\n\n1\n%s-input\n5\n10\n' "$first" "$first" ;;
  esac
  case "$first $second" in
    *-first\ *-second)
      case "$command" in
        have) printf '%s\n%s\n' "$second" "$first" ;;
        info)
          for item in "$second" "$first"; do
            printf '%s\n\n3\n%s\n%s\n%s\n5\n10\n' "$item" "$second" "$first" "$second"
          done ;;
        *) exit 1 ;;
      esac ;;
  esac
  printf '\n'
done >&4
