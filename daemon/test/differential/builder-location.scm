;; Regression: a builder that is outside the store is refused (see
;; builder-location.sh).
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-1) (srfi srfi-34))

(define mode (cadr (command-line)))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))

;; A store item that is a link to TARGET.
(define (link target)
  (add-file-tree-to-store store `("builder" symlink ,target)))

(define failures '())

;; Building a derivation whose builder is BUILDER: it succeeds when SAYS is
;; #f.  Else it fails for good and the build output holds SAYS, or, when REFUSED
;; is true, no build is started and SAYS is the whole answer, with status 1.
(define* (check name builder arguments says #:key refused (declared #t))
  (let* ((drv (derivation store name builder arguments
                          #:sources (cond ((not declared) '())
                                          ((store-path? builder)
                                           (list builder shell))
                                          (else (list shell)))))
         (port (open-output-string))
         (result
          (parameterize ((current-build-output-port port))
            (guard (c ((store-protocol-error? c)
                       (cons (store-protocol-error-status c)
                             (store-protocol-error-message c))))
              (build-derivations store (list drv))
              (cons 0 ""))))
         (output (get-output-string port))
         (ok (cond ((not says) (= 0 (car result)))
                   (refused
                    (and (= 1 (car result))
                         (string=? (cdr result) says)
                         (not (string-contains output "@ build-started"))))
                   (else
                    (and (= 100 (car result))
                         (string=? (cdr result)
                                   (string-append "build of `"
                                                  (derivation-file-name drv)
                                                  "' failed"))
                         (string-contains output says))))))
    (format #t "~a: ~a (status ~a)~%" name (if ok "pass" "FAIL") (car result))
    (unless ok
      (format #t "  message ~s; output:~%~a~%" (cdr result) output)
      (set! failures (cons name failures)))))

(check "link-inside-the-store" (link shell) '("-c" "echo > \"$out\"") #f)
;; The case of tests/derivations.scm, "builder is outside the store".  Inside
;; the chroot the target of that link is not there.
(check "link-to-the-daemon" (link "/proc/self/exe") '("--no-such-option")
       (cond ((equal? (getenv "BUILDER_LOCATION_PROC_LINKS") "0")
              (string-append "in phase exec: reading symbolic link "
                             "'/proc/self': Invalid argument"))
             ((string=? mode "direct") "' is outside the store")
             (else "in phase exec: getting status of `")))
(check "link-out-of-the-store" (link "/dev/null") '()
       "derivation builder `/dev/null' is outside the store")
;; A builder which is not declared is not in the sandbox, which holds the
;; declared inputs only.  Without a sandbox it is found where it is.
(check "builder-not-declared" shell '("-c" "echo > \"$out\"")
       (if (string=? mode "direct") #f "in phase exec: getting status of `")
       #:declared #f)
;; C++ startBuilder takes the base name of the builder before anything else
;; and throws for a name with no slash; one with a slash reaches the exec phase.
(check "relative-name" "bash" '() "invalid file name `bash'" #:refused #t)
(check "relative-name-with-a-directory" "bin/bash" '()
       "not an absolute path: `bin/bash'")
;; A name, not only a link, that is outside the store.
(check "name-outside-the-store" "/dev/null" '()
       "derivation builder `/dev/null' is outside the store")

(close-connection store)
(if (null? failures)
    (format #t "builder location, ~a: PASS~%" mode)
    (begin
      (format #t "builder location, ~a: FAIL ~s~%" mode (reverse failures))
      (exit 1)))
