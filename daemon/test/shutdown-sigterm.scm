;;; H11: SIGTERM must not wait forever for idle sessions.
;;;
;;; HS_SHUTDOWN_ROLE=idle: open a connection, do one round-trip, then
;;; keep the connection open with a set-build-options probe every
;;; 0.2s.  That probe cannot raise on a healthy daemon (it touches
;;; no store contents); when the daemon closes the connection the
;;; probe raises, we write the idle-closed marker and exit 0.  This
;;; is the browser sandbox shape: connected for a long time,
;;; holding no work.
;;;
;;; HS_SHUTDOWN_ROLE=builder: build one fifo-blocked derivation.
;;; The builder script writes builder-started, waits for the
;;; release file, writes its output; on completion this process
;;; writes builder-done and records the output path.
(use-modules (guix store) (guix derivations) (guix tests)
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
  ((idle)
   (define s (open-test))
   (mark "idle-ready")
   (let loop ()
     (guard (condition (#t #t))
       (set-build-options s)
       (usleep 200000)
       (loop)))
   (mark "idle-closed")
   (format #t "idle holder: connection closed by daemon: PASS~%"))
  ((builder)
   (define warm (open-test))
   (define shell (add-to-store warm "bash" #t "sha256"
                   (search-bootstrap-binary "bash" "x86_64-linux")))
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
   ;; No same-connection probe here: at a stop the daemon closes a
   ;; session that has gone idle between operations (by design), so
   ;; a follow-up op on this connection can lose the race and die
   ;; with EPIPE even though the build result was delivered.  This
   ;; call returning at all is the validity proof -- the daemon
   ;; returns success only after registering the output -- and the
   ;; shell script asserts the output file and the @ build-succeeded
   ;; trace.  (GREEN3 died exactly here: build-succeeded seen, then
   ;; EPIPE on this probe after the drain closed the idle session.)
   (mark "builder-done")
   (format #t "shutdown builder: completed during drain: PASS~%"))
  (else (error "unknown HS_SHUTDOWN_ROLE" role)))
