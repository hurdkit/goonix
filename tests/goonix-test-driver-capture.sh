#!/usr/bin/env bash
# goonix: consecutive tests may capture stdout without capturing the reporter.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root" || exit 1
fixture=$(mktemp "$root/test-driver-capture.XXXXXX.scm")
trap 'rm -f -- "$fixture"' EXIT
cat > "$fixture" <<'SCM'
(use-modules (srfi srfi-64) (ice-9 textual-ports))
(test-begin "capture")
(define (capture thunk)
  (let ((file (tmpnam)) (saved (dup 1)))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (call-with-output-file file
          (lambda (port)
            (dynamic-wind
              (lambda () (dup2 (fileno port) 1))
              (lambda () (parameterize ((current-output-port port)) (thunk)))
              (lambda () (force-output port) (dup2 saved 1))))))
      (lambda () (close-fdes saved)))
    (let ((text (call-with-input-file file get-string-all)))
      (delete-file file)
      text)))
(test-assert "first"
  (string= "one" (capture (lambda () (display "one")))))
(test-assert "second"
  (string= "two" (capture (lambda () (display "two")))))
(test-end)
SCM
log=$fixture.log
trs=$fixture.trs
trap 'rm -f -- "$fixture" "$log" "$trs"' EXIT
# This test invokes the driver directly rather than through itself.
if test -n "${GUILE:-}"; then guile_cmd=$GUILE; else guile_cmd=guile; fi
"$guile_cmd" --no-auto-compile -L "$root" -e main build-aux/test-driver.scm \
  --test-name="$fixture" --log-file="$log" --trs-file="$trs" \
  --brief=no --color-tests=no -- "$fixture"
for case in first second; do
  grep -q "^:test-result: PASS capture: $case " "$trs" || {
    printf 'output capture made %s fail\n' "$case" >&2; exit 1;
  }
done
test "$(grep -c '^result: PASS$' "$log")" -eq 2 || {
  echo 'the driver did not retain both reports in its log' >&2; exit 1;
}
