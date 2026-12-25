;; The daemon reads of a derivation as much as its file holds, as the C++
;; daemon does, and gives the realised output of a derivation only when that is
;; valid (C++ derivationFromPath).
(use-modules (guix store) (guix derivations) (srfi srfi-34)
             (ice-9 textual-ports))

(setvbuf (current-output-port) 'line)

(define fixture (getenv "GOONIX_DERIVATION_READ_FIXTURE"))

(define (connect)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:use-substitutes? #f #:offload? #f)
    store))

(define failures 0)

;; The request THUNK makes of the daemon is refused, naming NAMED, and the
;; daemon goes on: another client is answered.  A daemon which ends the
;; connection instead has not refused.
(define (check what named thunk)
  (let* ((failure #f)
         (answer (guard (c ((store-protocol-error? c)
                            (set! failure (store-protocol-error-message c))
                            #f)
                           (#t 'no-answer))
                   (thunk)))
         (alive? (false-if-exception
                  (let ((other (connect)))
                    (valid-path? other
                                 (string-append
                                  (%store-prefix)
                                  "/00000000000000000000000000000000-x"))
                    (close-connection other)
                    #t)))
         (ok? (and failure (string-contains failure named) alive? #t)))
    (unless ok?
      (set! failures (+ failures 1)))
    (format #t "~a ~a: ~a~a~%" (if ok? "PASS" "FAIL") what
            (or failure (format #f "answered ~s" answer))
            (if alive? "" "; the daemon is gone"))))

(define store (connect))

;; A derivation which is not valid: the text of a valid one, under another name
;; in the store.
(define made (derivation store "made" "/bin/sh" '()))
(define unregistered
  (string-append (%store-prefix) "/00000000000000000000000000000000-made.drv"))
(call-with-output-file unregistered
  (lambda (port)
    (display (call-with-input-file (derivation-file-name made) get-string-all)
             port)))
(check "the output of a derivation which is not valid" "made.drv"
       (lambda () (query-realised-output/direct store unregistered "out")))

;; Last: a daemon which reads this without end does not come back.
(define endless (string-append fixture "/endless"))
(symlink "/dev/zero" endless)
(check "a derivation which names an endless device" "endless.drv"
       (lambda () (add-to-store store "endless.drv" #t "sha256" endless)))

(false-if-exception (close-connection store))
(unless (zero? failures)
  (error "failed cases" failures))
(format #t "derivation reads: PASS~%")
