;; Regression: an unprivileged sandbox's declared synthetic uid/gid are the
;; builder's actual ids, and every group it reports accepts chgrp.
;;
;; Run with a fresh store and an unprivileged daemon with no build-user pool.
;; The standard seed supplies the bootstrap shell and the static-binaries
;; archive used by %bootstrap-coreutils&co.  The full coreutils package is not
;; built and no host tool is used by the builder.
(use-modules (guix store) (guix derivations) (guix packages) (guix tests)
             (gnu packages bootstrap)
             (ice-9 match) (ice-9 rdelim) (ice-9 textual-ports)
             (srfi srfi-1) (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define shell (add-to-store store "bash" #t "sha256"
                            (search-bootstrap-binary "bash" (%current-system))))
(define tools-drv (package-derivation store %bootstrap-coreutils&co))
(define tools (derivation->output-path tools-drv))
(define script
  (add-text-to-store store "sandbox-synthetic-gid-builder.sh" "\
set -u
PATH=$tools/bin:/path-not-set
: > $out
exec >> $out
errors=$NIX_BUILD_TOP/chgrp-errors
uid=$(id -u)
gid=$(id -g)
groups=$(id -G)
printf 'uid=%s gid=%s groups=%s\\n' \"$uid\" \"$gid\" \"$groups\"
# Use the real executables, not shell builtins.  Record every attempted gid,
# including an unmapped overflow group, and do not hide its failure.
failed=
for group in $groups; do
  if chgrp \"$group\" $out >$errors 2>&1; then
    printf 'chgrp %s ok\\n' \"$group\"
  else
    status=$?
    printf 'chgrp %s failed status=%s: ' \"$group\" \"$status\"
    while IFS= read -r line; do printf '%s\\n' \"$line\"; done < $errors
    failed=1
  fi
done
if test -n \"$failed\"; then
  printf 'synthetic gid: FAIL (a reported group rejects chgrp)\\n'
else
  printf 'synthetic gid: PASS\\n'
fi
"))

(define drv
  (derivation store "sandbox-synthetic-gid" shell (list "-e" script)
              #:inputs (list (derivation-input tools-drv '("out")))
              #:env-vars `(("tools" . ,tools))
              #:sources (list shell script)))
(define out (derivation->output-path drv))
(assert (not (valid-path? store out)) "synthetic gid fixture reused a valid output")
(build-derivations store (list drv))

(define text (call-with-input-file out get-string-all))
(display text)
(define lines (filter (lambda (line) (not (string-null? line)))
                      (string-split text #\newline)))
(define identity (find (lambda (line) (string-prefix? "uid=" line)) lines))
(define groups
  (and identity
       (let ((marker (string-contains identity " groups=")))
         (and marker
              (filter (lambda (s) (not (string-null? s)))
                      (string-split (substring identity (+ marker 8)) #\space))))))
(assert groups (format #f "missing uid/gid/groups evidence in ~s" text))
(assert (string-prefix? "uid=30001 gid=30000 " identity)
        (string-append "unexpected synthetic identity: " identity))
(define (numeric? text)
  (and (> (string-length text) 0)
       (string-every char-set:digit text)))
(assert (every numeric? groups) "id -G did not produce numeric groups")
(assert (>= (length (delete-duplicates groups string=?)) 2)
        "test would pass by omitting the second group")

(for-each
 (lambda (group)
   (assert (string-contains text (string-append "chgrp " group " "))
           (string-append "no chgrp attempted for reported group " group))
   (assert (string-contains text (string-append "chgrp " group " ok"))
           (string-append "chgrp failed for reported group " group)))
 groups)
(assert (string-contains text "synthetic gid: PASS") "builder reported gid failure")
(close-connection store)
(format #t "synthetic uid/gid and every reported group accepts chgrp: PASS~%")
