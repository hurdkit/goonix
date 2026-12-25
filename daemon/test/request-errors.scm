;; The client side of request-errors.sh: what the connection is after a request
;; which the daemon refuses.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
;; A write on a connection which the daemon closed is an error, not the end of
;; this process.
(sigaction SIGPIPE SIG_IGN)
(%graft? #f)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define (connect)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:offload? #f #:use-substitutes? #f)
    store))

(define (item name)
  (string-append (%store-prefix) "/00000000000000000000000000000000-" name))

;; What the daemon answers to PROC: (ok . VALUE), (refused . MESSAGE), or
;; (gone . KEY) when the connection is no use any more.
(define (answer store proc)
  (catch #t
    (lambda ()
      (guard (c ((store-protocol-error? c)
                 (cons 'refused (store-protocol-error-message c))))
        (cons 'ok (proc store))))
    (lambda (key . args)
      (cons 'gone key))))

;; Whether the daemon still serves STORE.
(define (serves? store)
  (equal? '(ok . #f)
          (answer store (lambda (store) (valid-path? store (item "none"))))))

(define (refusal? result text)
  (and (eq? 'refused (car result))
       (->bool (string-contains (cdr result) text))))

(define (refused name text then proc)
  (let* ((store (connect))
         (result (answer store proc)))
    ;; Shown in client.log whether or not it is what is expected.
    (format #t "  got ~s~%" result)
    (expect (string-append name ": the client is told") (refusal? result text))
    (case then
      ((ends) (expect (string-append name ": the connection ends")
                      (not (serves? store))))
      ((stays) (expect (string-append name ": the connection stays")
                       (serves? store))))
    (false-if-exception (close-connection store))))

;; Refused before the daemon begins the work.
(refused "a path outside the store" "not in the store" 'ends
  (lambda (store) (references store "/etc/passwd")))
(refused "a temporary root outside the store" "not in the store" 'ends
  (lambda (store) (add-temp-root store "/etc/passwd")))
(refused "a reference outside the store" "is not a valid store path" 'ends
  (lambda (store) (add-text-to-store store "text" "text" '("/etc/passwd"))))
(refused "a build of a path outside the store" "not in the store" 'ends
  (lambda (store) (build-things store (list "/etc/passwd"))))

;; Errors of the work.
(refused "asking about a path outside the store" "not in the store" 'stays
  (lambda (store) (valid-path? store "/etc/passwd")))
(refused "an unknown hash algorithm" "unknown hash" 'stays
  (lambda (store)
    (add-to-store store "file" #f "crc32"
                  (search-bootstrap-binary "bash" (%current-system)))))
(refused "a path which is not valid" "is not valid" 'stays
  (lambda (store) (query-path-info store (item "none"))))
(refused "a failed build" "failed" 'stays
  (lambda (store)
    (let* ((bash (add-to-store store "bash" #t "sha256"
                               (search-bootstrap-binary "bash"
                                                        (%current-system))))
           (drv (derivation store "request-errors-fails" bash
                            '("-c" "exit 1") #:sources (list bash))))
      (build-derivations store (list drv)))))

;; A request much longer than the daemon takes.  C++ takes a text of any size.
;; Whichever it is, the client reads the answer.
(let* ((store (connect))
       (text (make-string (* 65 1024 1024) #\a))
       (result (answer store
                       (lambda (store)
                         (add-text-to-store store "long" text)))))
  (case (car result)
    ((ok) (expect "a long text: it is taken" (serves? store)))
    (else
     (expect "a long text: the client is told"
             (or (refusal? result "too large")
                 (begin (format #t "  got ~s~%" result) #f)))
     (expect "a long text: the connection ends" (not (serves? store))))))

(exit (if (zero? failures) 0 1))
