;; The client side of builder-malloc.sh: two builds which write down the
;; GLIBC_TUNABLES they find.
(use-modules ((guix utils) #:select (%current-system target-hurd?))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 textual-ports))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))
(define builder
  (add-text-to-store store "builder-malloc.sh"
                     "printf %s \"${GLIBC_TUNABLES-nothing}\" > \"$out\"\n"))

(define (found name variables)
  (let ((drv (derivation store (string-append "builder-malloc-" name)
                         shell (list "-e" builder)
                         #:sources (list shell builder)
                         #:env-vars variables)))
    (build-derivations store (list drv))
    (call-with-input-file (derivation->output-path drv) get-string-all)))

(define status 0)
(define (check label expected value)
  (if (string=? expected value)
      (format #t "PASS ~a~%" label)
      (begin
        (format #t "FAIL ~a: expected ~s, found ~s~%" label expected value)
        (set! status 1))))

(check "what the daemon adds"
       (if (target-hurd? (%current-system))
           "glibc.malloc.mxfast=0"
           "nothing")
       (found "plain" '()))
(check "the derivation's own value stands"
       "glibc.malloc.tcache_count=0"
       (found "own" '(("GLIBC_TUNABLES" . "glibc.malloc.tcache_count=0"))))
(exit status)
