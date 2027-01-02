;; The client of file-limit.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             ((gcrypt hash) #:select (sha256))
             (rnrs bytevectors)
             (ice-9 format)
             (ice-9 popen)
             (ice-9 textual-ports)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

;; The limit on open files the daemon was started with.
(define limit (getenv "FILE_LIMIT"))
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

;; What PROGRAM finds as its limit when another starts it with the daemon's:
;; a C library which hands limits through exec gives it the limit, as Linux
;; does; one which does not, as the Hurd did before its library changed,
;; gives it 1024.  Probed for each of the two programs this test looks at:
;; the shell of a builder, and /bin/sh, the program behind the #! of the
;; builtin builder.
(define (executed-limit program)
  (let* ((port (open-pipe* OPEN_READ "bash" "-c"
                           (format #f
                                   "ulimit -S -n ~a && exec \"$1\" -c 'ulimit -S -n'"
                                   limit)
                           "bash" program))
         (answer (string-trim-right (get-string-all port))))
    (close-pipe port)
    answer))

(define builder-limit (executed-limit shell))
(define builtin-limit (executed-limit "/bin/sh"))

(define builder
  (built (derivation store "file-limit" shell '("-c" "ulimit -S -n > $out")
                     #:sources (list shell))))
(format #t "  builder: ~a, behind exec ~a~%" builder builder-limit)
(expect "a builder sees the limit a program is given behind exec"
        (string=? builder builder-limit))

;; A builtin download of a fixed output, whose contents are the limit which
;; its program found.
(define builtin
  (built (derivation store "file-limit-builtin" "builtin:download" '()
                     #:env-vars '(("url" . "http://127.0.0.1:1/limit"))
                     #:hash (sha256 (string->utf8 (string-append builtin-limit "\n")))
                     #:hash-algo 'sha256)))
(format #t "  builtin: ~a, behind exec ~a~%" builtin builtin-limit)
(expect "so does the program of a builtin builder"
        (string=? builtin builtin-limit))

(exit (if (zero? failures) 0 1))
