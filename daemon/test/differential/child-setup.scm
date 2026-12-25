;; Regression: what a daemon answers when it cannot set up or execute a
;; builder (see child-setup.sh).
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define scenario (cadr (command-line)))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))

;; Build DRV: (STATUS . MESSAGE), and what came as build output.
(define (attempt drv)
  (let ((port (open-output-string)))
    (let ((result
           (parameterize ((current-build-output-port port))
             (guard (c ((store-protocol-error? c)
                        (cons (store-protocol-error-status c)
                              (store-protocol-error-message c))))
               (build-derivations store (list drv))
               (cons 0 "")))))
      (values (car result) (cdr result) (get-output-string port)))))

(if (string=? scenario "early")
    (let* ((script (add-text-to-store store "early.sh" "echo > \"$out\"\n"))
           (drv (derivation store "early-failure" shell (list "-e" script)
                            #:sources (list shell script))))
      (call-with-values (lambda () (attempt drv))
        (lambda (status message output)
          (format #t "status ~a; message ~s; output:~%~a~%" status message output)
          (assert (= 1 status) "a failed setup is not the build's failure")
          (assert (string-prefix?
                   "while setting up the child process: in phase " message)
                  "the message is not the child's line")
          (assert (string-contains message "`/goonix-no-such-source'")
                  "the message does not name what is missing")
          (assert (not (string-contains output "@ build-started"))
                  "a build that never started was traced"))))
    (let* ((missing (string-append (dirname shell) "/no-such-builder"))
           (drv (derivation store (string-append "missing-builder-" scenario)
                            missing '() #:sources (list shell))))
      (call-with-values (lambda () (attempt drv))
        (lambda (status message output)
          (format #t "status ~a; message ~s; output:~%~a~%" status message output)
          (assert (= 100 status) "a missing builder is a permanent failure")
          (assert (string=? message (string-append
                                     "build of `" (derivation-file-name drv)
                                     "' failed"))
                  "the message is not C++'s")
          (assert (string-contains
                   output "while setting up the child process: in phase exec: ")
                  "the line is not in the build output")))))

(close-connection store)
(format #t "child setup, ~a: PASS~%" scenario)
