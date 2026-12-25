;; The client of own-failures.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define step (cadr (command-line)))
(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define outcome
  (let* ((shell (add-to-store store "bash" #t "sha256"
                              (search-bootstrap-binary "bash"
                                                       (%current-system))))
         (drv (derivation store "refused" shell '("-c" "echo done > $out")
                          #:sources (list shell))))
    (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
      (build-derivations store (list drv))
      'built)))

(format #t "  ~a: ~s~%" step outcome)
(if (string=? step "refused")
    (expect "the build whose output is refused fails"
            (not (eq? 'built outcome)))
    (expect "it is not remembered as a failed build" (eq? 'built outcome)))
(exit (if (zero? failures) 0 1))
