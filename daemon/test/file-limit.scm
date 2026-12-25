;; The client of file-limit.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             ((gcrypt hash) #:select (sha256))
             (rnrs bytevectors)
             (ice-9 format)
             (ice-9 textual-ports)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define expected (getenv "FILE_LIMIT"))
(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

;; What is in the output of DRV, or the error of its build.
(define (built drv)
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-derivations store (list drv))
    (string-trim-right
     (call-with-input-file (derivation->output-path drv) get-string-all))))

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define builder
  (built (derivation store "file-limit" shell '("-c" "ulimit -S -n > $out")
                     #:sources (list shell))))
(format #t "  builder: ~a~%" builder)
(expect "a builder sees the limit the daemon was started with"
        (string=? builder expected))

;; A builtin download of a fixed output, whose contents are the limit which
;; its program found.
(define builtin
  (built (derivation store "file-limit-builtin" "builtin:download" '()
                     #:env-vars '(("url" . "http://127.0.0.1:1/limit"))
                     #:hash (sha256 (string->utf8 (string-append expected "\n")))
                     #:hash-algo 'sha256)))
(format #t "  builtin: ~a~%" builtin)
(expect "so does the program of a builtin builder"
        (string=? builtin expected))

(exit (if (zero? failures) 0 1))
