;; Regression: a fixed-output build that makes another hash than the declared
;; one fails, and before it fails the daemon tells the client both hashes in
;; an "@ hash-mismatch PATH ALGORITHM EXPECTED ACTUAL" trace, as the C++
;; daemon does.  Without it `guix build' cannot say what the actual hash was,
;; which is how a new fixed-output hash is found.  One flat and one recursive
;; output; the builder is the test seed's static bash and its builtins only.
(use-modules (guix store) (guix derivations) (guix base32) (guix hash)
             (gcrypt hash) (rnrs bytevectors) (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define fixture (getenv "GOONIX_MISMATCH_FIXTURE"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define cached-bash
  (string-append (getenv "HOME") "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash"))
(define shell (add-to-store store "bash" #t "sha256" cached-bash))
(define script
  (add-text-to-store store "fixed-output-mismatch.sh" "printf probe > $out\n"))
(define declared (make-bytevector 32 0))

;; What the builder makes, hashed here the way the daemon hashes it.
(define sample (string-append fixture "/sample"))
(call-with-output-file sample (lambda (port) (display "probe" port)))
(define flat-actual (bytevector->nix-base32-string (sha256 (string->utf8 "probe"))))
(define nar-actual (bytevector->nix-base32-string (file-hash* sample #:recursive? #t)))

(define (check name recursive? algorithm actual)
  (let* ((drv (derivation store name shell (list "-e" script)
                          #:sources (list shell script)
                          #:hash declared #:hash-algo 'sha256
                          #:recursive? recursive?))
         (out (derivation->output-path drv))
         (failed? #f)
         (output
          (call-with-output-string
            (lambda (port)
              (parameterize ((current-build-output-port port))
                (set! failed?
                      (guard (condition ((store-protocol-error? condition) #t))
                        (build-derivations store (list drv))
                        #f))))))
         (line (string-append "@ hash-mismatch " out " " algorithm " "
                              (bytevector->nix-base32-string declared) " "
                              actual)))
    (display output)
    (assert failed? (string-append name ": the wrong hash was accepted"))
    (assert (not (valid-path? store out))
            (string-append name ": the mismatched output became valid"))
    (assert (string-contains output line)
            (string-append name ": no trace " line))
    (format #t "~a: both hashes reported: PASS~%" name)))

(check "fixed-output-mismatch-flat" #f "sha256" flat-actual)
(check "fixed-output-mismatch-recursive" #t "r:sha256" nar-actual)
(close-connection store)
(format #t "fixed-output mismatch reports both hashes: PASS~%")
