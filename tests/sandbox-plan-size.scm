;;; goonix: refuse a system build plan that the sandbox helper cannot read.

(use-modules (guix)
             (guix store)
             (guix monads)
             (guix diagnostics)
             (guix derivations)
             (guix tests)
             ((guix scripts system) #:select (perform-action))
             (gnu packages bootstrap)
             (ice-9 match)
             (srfi srfi-1)
             (srfi srfi-34)
             (srfi srfi-64))

(test-begin "sandbox-plan-size")

(define store (open-connection-for-tests))
(%graft? #f)
(define guile-drv (package-derivation store %bootstrap-guile))
(define program
  (string-append (derivation->output-path guile-drv) "/bin/guile"))

;; These are distinct store items, not one item repeated to inflate a count.
;; None is built: this test checks what happens before the daemon is asked to.
(define sources
  (map (lambda (n)
         (add-text-to-store store (format #f "sandbox-plan-input-~5,'0d" n)
                            (number->string n)))
       (iota 7500)))
(define large
  (derivation store "large-sandbox-plan" program '("--version")
              #:inputs (list (derivation-input guile-drv))
              #:sources sources))
(define called? #f)
(format (current-error-port) "large-sandbox-plan: ~a distinct sources~%"
        (length sources))

(define (attempt)
  (set! called? #f)
  (mock ((guix scripts system) system-derivation-for-action
         (lambda* (#:rest args) (return large)))
    (mock ((guix derivations) built-derivations
           (lambda (drvs)
             (set! called? #t)
             (return #t)))
      (with-store store
        (run-with-store store
          (mbegin %store-monad
            (set-guile-for-build (default-guile))
            (perform-action 'build
                            (image (operating-system (operating-system)))
                            #:use-substitutes? #f))
          #:system (%current-system))))))

(test-assert "an oversized system sandbox plan is refused before building"
  (guard (c ((formatted-message? c)
             (let ((message (apply format #f
                                   (formatted-message-string c)
                                   (formatted-message-arguments c))))
               (format (current-error-port)
                       "large-sandbox-plan: refused before build; ~a~%"
                       message)
               (and (not called?)
                    (string-contains message "sandbox plan")
                    (string-contains message "1048576")))))
    (attempt)
    (format (current-error-port)
            "large-sandbox-plan: reached the build request; no refusal~%")
    #f))

(test-assert "the oversized build request was never made"
  (not (module-ref (current-module) 'called?)))

(test-end "sandbox-plan-size")
