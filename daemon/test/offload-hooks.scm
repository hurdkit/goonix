;;; The builds of offload-hooks.sh, offered to its hook.  Exits with 0 when the
;;; request of CASE ends as it should.
;;;
;;; Usage: offload-hooks.scm CASE

(use-modules (guix store)
             (guix tests)
             (guix derivations)
             (guix packages)
             (ice-9 match)
             (srfi srfi-1)
             (srfi srfi-34))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #t
                   #:max-build-jobs 2)

(define (make-drv name . inputs)
  (let ((script (add-text-to-store store (string-append name ".sh")
                                   "echo built >$out\n" '()))
        (bash (add-to-store store "bash" #t "sha256"
                            (search-bootstrap-binary "bash"
                                                     (%current-system)))))
    (derivation store name bash (list "-e" script)
                #:inputs (cons* (list bash) (list script) (map list inputs)))))

(define (build . drvs)
  "Build DRVS; return #t when all of their outputs are valid afterwards."
  (guard (c ((store-protocol-error? c) #f))
    (build-derivations store drvs)
    (every (lambda (drv)
             (valid-path? store (derivation->output-path drv)))
           drvs)))

(define succeeded?
  (match (command-line)
    ;; A first goal, then two which are offered at the same time: one hook
    ;; declined before and is kept, the other goal starts a second.
    ((_ "declined")
     (let ((first (make-drv "hooks-first")))
       (build (make-drv "hooks-left" first) (make-drv "hooks-right" first))))
    ;; One goal is declined while the other's hook is about to accept it.
    ((_ "accepted")
     (not (build (make-drv "hooks-kept") (make-drv "hooks-taken-accept"))))
    ;; One goal is declined while the other's hook is about to fail.
    ((_ "failed")
     (not (build (make-drv "hooks-fine") (make-drv "hooks-broken-bogus"))))
    ;; One goal's offer is accepted, then the other goal fails: the accepted one
    ;; is stopped.
    ((_ "cancelled")
     (not (build (make-drv "hooks-taken-soon") (make-drv "hooks-lost-bogus"))))
    ;; A goal which two clients wait for, and whose hook answers late.
    ((_ "outlived")
     (build (make-drv "hooks-shared-slow")))))

(exit succeeded?)
