;; A fixed-output build must get network from the slirp4netns the DAEMON
;; was configured with, not from a PATH entry: the daemon here runs with
;; PATH=/nonexistent and no GUIX_SLIRP4NETNS (see fixed-output-network.sh).
;; The builder is a Guile expression (as in tests/derivations.scm's
;; fixed-output localhost test) fetching a known body from an HTTP server
;; on the host loopback, reached through slirp's host address (10.0.2.2);
;; the result must match the declared hash of the body.  (Bash /dev/tcp
;; cannot be used: the static seed bash has no net redirections, and the
;; chroot /dev has no tcp node in either daemon.)
;;
;; Exit codes distinguish WHERE a failure happened:
;;   3 = probe could not be created/submitted (client-side fault; says
;;       nothing about the daemon's network handling)
;;   1 = the build ran and failed in the sandbox (fetch or hash)
;;   0 = fetched body matches the declared hash
;; With GOONIX_SLIRP_PATH_PROBE_ONLY=1 the client stops after printing the
;; .drv path (creation check only; nothing is built).
(use-modules (guix store) (guix derivations) (guix hash) (guix packages)
             (gnu packages bootstrap)
             (gcrypt hash) (rnrs bytevectors) (srfi srfi-34)
             (ice-9 textual-ports))

(define (fail-create stage condition)
  (format (current-error-port)
          "probe could not be created (~a): ~a~%" stage condition)
  (exit 3))

(define (assert condition message)
  (unless condition (error message)))

(define port-number (string->number (getenv "GOONIX_SLIRP_PATH_PORT")))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define body "fixed-output-network probe body\n")
(define url
  (string-append "http://10.0.2.2:" (number->string port-number) "/body.txt"))

(define drv
  (guard (condition (#t (fail-create "derivation" condition)))
    (build-expression->derivation
     store "fixed-output-network-probe"
     `(begin
        (use-modules (web client)
                     (srfi srfi-11)
                     (rnrs io ports))

        ;; Neutralize 'set-port-encoding!' because guile-bootstrap cannot
        ;; open iconv descriptors contrary to what 'read-response' expects.
        (set! (@ (guile) set-port-encoding!) (const #t))

        (let-values (((response payload)
                      (http-get ,url #:decode-body? #f)))
          (call-with-output-file %output
            (lambda (port)
              (put-bytevector port payload)))))
     #:guile-for-build (package-derivation store %bootstrap-guile (%current-system))
     #:hash-algo 'sha256
     #:hash (sha256 (string->utf8 body))
     #:recursive? #f)))
(define out
  (guard (condition (#t (fail-create "output-path" condition)))
    (derivation->output-path drv)))

(if (getenv "GOONIX_SLIRP_PATH_PROBE_ONLY")
    (begin
      (format #t "probe drv: ~a~%" (derivation-file-name drv))
      (format #t "probe out: ~a~%" out)
      (close-connection store)
      (exit 0)))

(format #t "probe drv: ~a~%" (derivation-file-name drv))
(guard (condition ((store-protocol-error? condition)
                   (format (current-error-port)
                           "fetch failed in the sandbox: ~a~%"
                           (store-protocol-error-message condition))
                   (exit 1))
                  (#t (fail-create "submit" condition)))
  (build-derivations store (list drv)))
(assert (valid-path? store out) "the fetched output is not valid")
(let ((got (call-with-input-file out get-string-all)))
  (assert (string=? got body) (string-append "output body mismatch: " got)))
(format #t "fixed-output build reached the host through slirp: PASS~%")
(close-connection store)
