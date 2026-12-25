;; The daemon reads the input of a derivation only when its name is a store
;; path, and to resolve a derivation only when the input is valid (C++
;; derivationFromPath).
(use-modules (guix store) (guix derivations) (gcrypt hash)
             (rnrs bytevectors) (srfi srfi-34)
             (ice-9 string-fun) (ice-9 textual-ports))

(setvbuf (current-output-port) 'line)

(define fixture (getenv "GOONIX_DERIVATION_INPUTS_FIXTURE"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define (read-file file)
  (call-with-input-file file get-string-all))

(define dependency (derivation store "dependency" "/bin/sh" '()))
(define dependency-file (derivation-file-name dependency))
(define inputs (list (derivation-input dependency '("out"))))

;; The text of DRV's file with PATH where the name of its input was, added to
;; the store under NAME.
(define (with-input drv name path)
  (add-text-to-store store name
                     (string-replace-substring
                      (read-file (derivation-file-name drv))
                      dependency-file path)
                     (list dependency-file)))

(define (copy-to file)
  (call-with-output-file file
    (lambda (port) (display (read-file dependency-file) port)))
  file)

(define failures 0)

(define (refused what drv)
  (let* ((failure #f)
         (answer (guard (c ((store-protocol-error? c)
                            (set! failure (store-protocol-error-message c))
                            #f))
                   (call-with-values
                       (lambda () (query-build-graph store drv))
                     list))))
    (unless failure
      (set! failures (+ failures 1)))
    (format #t "~a ~a: ~a~%" (if failure "PASS" "FAIL") what
            (or failure (format #f "answered ~s" answer)))))

;; The C++ daemon reads this one: GOONIX_INPUTS_OUTSIDE_CASE=0 leaves it out
;; there.
(unless (equal? (getenv "GOONIX_INPUTS_OUTSIDE_CASE") "0")
  (refused "an input which is not in the store"
         (with-input
          (derivation store "fixed" "/bin/sh" '()
                      #:inputs inputs
                      #:hash (sha256 (string->utf8 "fixed"))
                      #:hash-algo 'sha256)
          "fixed.drv"
          (copy-to (string-append fixture "/outside.drv")))))

(refused "an input which is not valid, for resolution"
         (with-input
          (derivation store "addressed" "/bin/sh" '()
                      #:inputs inputs
                      #:addressing 'content)
          "addressed.drv"
          (copy-to (string-append (%store-prefix)
                                  "/00000000000000000000000000000000-made.drv"))))

(close-connection store)
(unless (zero? failures)
  (error "failed cases" failures))
(format #t "derivation inputs: PASS~%")
