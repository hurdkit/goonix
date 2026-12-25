;;; H11: SIGTERM must not wait forever for idle sessions.
;;;
;;; HS_SHUTDOWN_ROLE=idle and =recent: open a connection, do one round-trip,
;;; then ask nothing more and wait until the daemon closes it.  This is the
;;; browser sandbox shape: connected, holding no work.  The script starts the
;;; first long before the signal and the second just before it.  Each writes
;;; ROLE-ready, and ROLE-closed once its connection is closed.
;;;
;;; HS_SHUTDOWN_ROLE=builder: build one fifo-blocked derivation.
;;; The builder script writes builder-started, waits for the
;;; release file, writes its output; on completion this process
;;; writes builder-done and records the output path.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (srfi srfi-1) (srfi srfi-34))
(define fixture (getenv "HS_SHUTDOWN_FIXTURE"))
(define role (getenv "HS_SHUTDOWN_ROLE"))
(define (mark name)
  (call-with-output-file (string-append fixture "/" name)
    (lambda (port) (display "x\n" port))))
(define (open-test)
  (let ((s (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options s #:use-substitutes? #f #:offload? #f
                       #:max-build-jobs 2)
    s))
(%graft? #f)
;; The probe of the idle role writes to a connection that the daemon closes:
;; the write has to fail, not end this program, whatever it was started by.
(sigaction SIGPIPE SIG_IGN)
(case (string->symbol role)
  ((idle recent)
   (define s (open-test))
   (mark (string-append role "-ready"))
   ;; Nothing is asked from here on, so the connection becomes readable only
   ;; when the daemon closes it.
   (let wait ()
     (when (null? (car (select (list (store-connection-socket s)) '() '() 1)))
       (wait)))
   (mark (string-append role "-closed"))
   (format #t "~a holder: connection closed by daemon: PASS~%" role))
  ((builder)
   (define warm (open-test))
   (define shell (add-to-store warm "bash" #t "sha256"
                   (search-bootstrap-binary "bash" (%current-system))))
   (define script
     (add-text-to-store warm "shutdown-builder.sh"
       (string-append
        "printf started > '" fixture "/builder-started'\n"
        "while ! test -e '" fixture "/release-builder'; do\n"
        "  if read -t 1 _ < '" fixture "/tick'; then :; fi\n"
        "done\n"
        "printf done > $out\n")))
   (define drv (derivation warm "shutdown-blocked" shell (list "-e" script)
                 #:sources (list shell script)))
   (call-with-output-file (string-append fixture "/builder-output")
     (lambda (port) (display (derivation->output-path drv) port)))
   (mark "builder-armed")
   (build-derivations warm (list drv))
   ;; A client which asks after its build is served, also during a stop.
   (unless (valid-path? warm (derivation->output-path drv))
     (error "the output is not valid after build-derivations returned"))
   (mark "builder-done")
   (format #t "shutdown builder: completed during drain: PASS~%"))
  (else (error "unknown HS_SHUTDOWN_ROLE" role)))
