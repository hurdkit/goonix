;; The client side of homeless-shelter.sh: a build while /homeless-shelter
;; exists.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:offload? #f #:use-substitutes? #f)

(define bash
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define drv
  (derivation store "homeless-shelter" bash '("-c" "echo built > $out")
              #:sources (list bash)))

(define answer
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-derivations store (list drv))
    #t))

(expect "the build is refused"
        (or (and (string? answer)
                 (->bool (string-contains
                          answer
                          "directory `/homeless-shelter' exists; please remove it")))
            (begin (format #t "  got ~s~%" answer) #f)))
(expect "no output" (not (file-exists? (derivation->output-path drv))))

(exit (if (zero? failures) 0 1))
