;; Regression: a builder that is outside the store is refused (see
;; builder-location.sh).
(use-modules (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-1) (srfi srfi-34))

(define mode (cadr (command-line)))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" "x86_64-linux")))

;; A store item that is a link to TARGET.
(define (link target)
  (add-file-tree-to-store store `("builder" symlink ,target)))

(define failures '())

;; Building a derivation whose builder is BUILDER: it succeeds when SAYS is
;; #f, else it fails for good and the build output holds SAYS.
(define (check name builder arguments says)
  (let* ((drv (derivation store name builder arguments
                          #:sources (if (absolute-file-name? builder)
                                        (list builder shell)
                                        (list shell))))
         (port (open-output-string))
         (result
          (parameterize ((current-build-output-port port))
            (guard (c ((store-protocol-error? c)
                       (cons (store-protocol-error-status c)
                             (store-protocol-error-message c))))
              (build-derivations store (list drv))
              (cons 0 ""))))
         (output (get-output-string port))
         (ok (if says
                 (and (= 100 (car result))
                      (string=? (cdr result)
                                (string-append "build of `"
                                               (derivation-file-name drv)
                                               "' failed"))
                      (string-contains output says))
                 (= 0 (car result)))))
    (format #t "~a: ~a (status ~a)~%" name (if ok "pass" "FAIL") (car result))
    (unless ok
      (format #t "  message ~s; output:~%~a~%" (cdr result) output)
      (set! failures (cons name failures)))))

(check "link-inside-the-store" (link shell) '("-c" "echo > \"$out\"") #f)
;; The case of tests/derivations.scm, "builder is outside the store".  Inside
;; the chroot the target of that link is not there.
(check "link-to-the-daemon" (link "/proc/self/exe") '("--no-such-option")
       (if (string=? mode "direct")
           "' is outside the store"
           "in phase exec: getting status of `"))
(check "link-out-of-the-store" (link "/dev/null") '()
       "derivation builder `/dev/null' is outside the store")
(check "relative-name" "bash" '() "not an absolute path: `bash'")

(close-connection store)
(if (null? failures)
    (format #t "builder location, ~a: PASS~%" mode)
    (begin
      (format #t "builder location, ~a: FAIL ~s~%" mode (reverse failures))
      (exit 1)))
