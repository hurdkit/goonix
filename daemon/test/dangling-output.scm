;; A builder whose output is a symbolic link to nothing has made its output, as
;; with the C++ daemon (pathExists).  Real builds; the builder is the test
;; seed's static bash, with programs of the machine.
(use-modules (guix store) (guix derivations) (srfi srfi-34))

(setvbuf (current-output-port) 'line)

(define bin (getenv "GOONIX_DANGLING_OUTPUT_BIN"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define cached-bash
  (string-append (getenv "HOME") "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash"))
(define shell (add-to-store store "bash" #t "sha256" cached-bash))

(define script
  (add-text-to-store store "link.sh"
                     (string-append bin "/ln -s /nowhere/at/all $out\n")))

(define (link-output name addressing)
  (derivation store name shell (list "-e" script)
              #:sources (list shell script)
              #:addressing addressing))

(define failures 0)

(define (expect-built what drv mode)
  (let* ((failure #f)
         (output
          (call-with-output-string
            (lambda (port)
              (parameterize ((current-build-output-port port))
                (guard (c ((store-protocol-error? c)
                           (set! failure (store-protocol-error-message c))))
                  (build-derivations store (list drv) mode)))))))
    (when failure
      (set! failures (+ failures 1))
      (display output))
    (format #t "~a ~a: ~a~%" (if failure "FAIL" "PASS") what
            (or failure "built"))))

(define plain (link-output "plain" 'input))
(expect-built "a dangling link as an output" plain (build-mode normal))
(expect-built "the same, checked" plain (build-mode check))
(expect-built "a dangling link as a content-addressed output"
       (link-output "addressed" 'content) (build-mode normal))

(close-connection store)
(unless (zero? failures)
  (error "failed cases" failures))
(format #t "dangling outputs: PASS~%")
