;; The client side of build-leftovers.sh: run one build of the kind the first
;; argument names, in an unprivileged sandboxed daemon.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-34))

(define step (cadr (command-line)))
(define signal (getenv "LEFTOVERS_SIGNAL"))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f
                   #:keep-failed? (string=? step "keep")
                   #:timeout (and (string=? step "timeout") 2))
(%graft? #f)

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

;; The builder says that it runs, then waits until the file "release-STEP"
;; appears in the signal directory.
(define wait
  (string-append ": > " signal "/started-" step "\n"
                 "while ! test -e " signal "/release-" step "; do\n"
                 "  read -t 1 _ <> " signal "/tick || true\n"
                 "done\n"
                 "echo done > $out\n"))

(define (build body env)
  (let* ((script (add-text-to-store
                  store (string-append "leftovers-" step ".sh") body))
         (drv (derivation store (string-append "leftovers-" step)
                          shell (list "-e" script)
                          #:env-vars env
                          #:sources (list shell script))))
    (build-derivations store (list drv))))

(define (failing body env expected)
  (guard (c ((store-protocol-error? c)
             (unless (string-contains (store-protocol-error-message c) expected)
               (error "another failure" (store-protocol-error-message c)))))
    (build body env)
    (error "the build succeeded")))

(cond
 ((string=? step "succeed") (build "echo done > $out\n" '()))
 ((string=? step "fail") (failing "exit 1\n" '() "failed"))
 ((string=? step "keep") (failing "exit 1\n" '() "failed"))
 ((string=? step "timeout") (failing wait '() "failed"))
 ;; The graph of a path that is not in the store: the daemon fails before it
 ;; starts the builder.
 ((string=? step "setup")
  (failing "echo done > $out\n"
           '(("exportReferencesGraph" . "graph /nonexistent"))
           ""))
 ;; The client goes away while the builder runs.
 ((string=? step "cancel")
  (let ((builder (primitive-fork)))
    (when (zero? builder)
      (let loop ()
        (unless (file-exists? (string-append signal "/started-cancel"))
          (usleep 10000)
          (loop)))
      ;; Ends the parent, which is in the middle of its request.
      (kill (getppid) SIGKILL)
      (primitive-exit 0))
    (build wait '())))
 (else (build wait '())))

(format #t "~a: client done~%" step)
