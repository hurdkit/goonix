;; The client side of helper-words.sh.
(use-modules (guix store)
             (ice-9 binary-ports)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define etc (getenv "GUIX_CONFIGURATION_DIRECTORY"))
(define key (string-append etc "/signing-key.sec"))

;; What the daemon says to THUNK, called with a connection of its own.
(define (answer proc)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
      (proc store)
      "")))

(define (says name words proc)
  (let ((said (answer proc)))
    (expect name (or (->bool (string-contains said words))
                     (begin (format #t "  got ~s~%" said) #f)))))

(define (export-item store)
  (export-paths store (list (add-text-to-store store "item" "text"))
                (%make-void-port "w")))

(says "no signing key"
      (string-append "getting status of `" key "': No such file or directory")
      export-item)

(call-with-output-file key (lambda (port) (display "not a key" port)))
(chmod key #o644)
(says "a signing key which others may read"
      (string-append "file `" key "' should be secret (inaccessible to everybody else)!")
      export-item)

(says "a substitute helper which dies"
      (string-append "/guix-dies substitute' died unexpectedly")
      (lambda (store)
        (set-build-options store #:use-substitutes? #t #:offload? #f
                           #:substitute-urls '("http://127.0.0.1:9"))
        (substitutable-paths
         store
         (list (string-append (%store-prefix)
                              "/00000000000000000000000000000000-absent")))))

(exit (if (zero? failures) 0 1))
