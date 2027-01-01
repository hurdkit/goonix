;; With the shell from the test seed, count builder invocations without
;; relying on the order or the timing of the trace messages.
(use-modules (guix store) (guix derivations)
             ((guix hash) #:select (file-hash*))
             (gcrypt hash) (rnrs bytevectors) (srfi srfi-34)
             (ice-9 format) (ice-9 textual-ports))

(define failures 0)
(define (check name test)
  (let ((ok? (guard (c ((store-protocol-error? c)
                        (display (store-protocol-error-message c))
                        (newline)
                        #f))
               (test))))
    (unless ok? (set! failures (+ failures 1)))
    (format #t "~a ~a~%" (if ok? "PASS" "FAIL") name)))

(define socket-name (getenv "GUIX_DAEMON_SOCKET"))

(define fixture (getenv "TEST_DIRECTORY"))
(define store (open-connection socket-name))
(define (rounds n)
  (set-build-options store #:use-substitutes? #f #:offload? #f #:rounds n))
(rounds 1)
(%graft? #f)
(define shell
  (add-to-store store "bash" #t "sha256"
                (string-append (getenv "HOME")
                               "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash")))
(define (recipe name command . flags)
  (apply derivation store name shell (list "-ec" command) #:sources (list shell) flags))
(define (contents path)
  (call-with-input-file path get-string-all))
(define (registered? drv)
  (let* ((other (open-connection socket-name))
         (answer (valid-path? other (derivation->output-path drv))))
    (close-connection other)
    answer))

(check 'single-fixed-round
  (lambda ()
    (rounds 2)
    (let* ((marker (string-append fixture "/fixed-rounds"))
           (drv (recipe "single-fixed-round"
                        (format #f "printf x >> '~a'; printf probe > \"$out\"" marker)
                        #:hash (sha256 (string->utf8 "probe"))
                        #:hash-algo 'sha256 #:recursive? #f)))
      (build-derivations store (list drv))
      (format #t "fixed rounds ~s~%" (contents marker))
      (and (registered? drv) (equal? (contents marker) "x")
           (equal? (contents (derivation->output-path drv)) "probe")))))

(check 'recursive-sha1
  (lambda ()
    (rounds 1)
    (let ((sample (string-append fixture "/sample")))
      (call-with-output-file sample (lambda (p) (display "probe" p)))
      (let ((drv (recipe "recursive-sha1" "printf probe > \"$out\""
                         #:hash (file-hash* sample #:recursive? #t
                                            #:algorithm (hash-algorithm sha1))
                         #:hash-algo 'sha1 #:recursive? #t)))
        (build-derivations store (list drv))
        (and (registered? drv)
             (equal? (contents (derivation->output-path drv)) "probe"))))))

(close-connection store)
(exit (if (zero? failures) 0 1))
