;; A flat fixed output is a regular file without execute permission, as the
;; C++ daemon requires (build.cc registerOutputs); a recursive one may be
;; anything.  Real builds; the builder is the test seed's static bash, with
;; programs of the machine for what it cannot do itself.
(use-modules (guix store) (guix derivations) (guix hash)
             (gcrypt hash) (rnrs bytevectors) (srfi srfi-34))

(setvbuf (current-output-port) 'line)

(define fixture (getenv "GOONIX_PLAIN_FIXTURE"))
(define bin (getenv "GOONIX_PLAIN_BIN"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define cached-bash
  (string-append (getenv "HOME") "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash"))
(define shell (add-to-store store "bash" #t "sha256" cached-bash))

;; A file of the test's own with what the flat outputs declare.
(define stand-in (string-append fixture "/stand-in"))
(call-with-output-file stand-in (lambda (port) (display "probe" port)))
(define flat-hash (sha256 (string->utf8 "probe")))

;; What the recursive outputs declare.
(define (hash-of name make)
  (let ((sample (string-append fixture "/" name)))
    (make sample)
    (file-hash* sample #:recursive? #t)))
(define executable-hash
  (hash-of "executable-sample"
           (lambda (file)
             (call-with-output-file file (lambda (port) (display "probe" port)))
             (chmod file #o755))))
(define link-hash
  (hash-of "link-sample" (lambda (file) (symlink stand-in file))))

(define (program name . arguments)
  (string-append (string-join (cons (string-append bin "/" name) arguments))
                 "\n"))

(define failures 0)

;; Build a fixed output of HASH by the shell script TEXT, and see whether it
;; became valid (EXPECTED is `valid'), or the build failed with EXPECTED said,
;; or failed at all (EXPECTED is `refused').
(define (check what name text recursive? hash expected)
  (let* ((script (add-text-to-store store (string-append name ".sh") text))
         (drv (derivation store name shell (list "-e" script)
                          #:sources (list shell script)
                          #:hash hash #:hash-algo 'sha256
                          #:recursive? recursive?))
         (out (derivation->output-path drv))
         (failure #f)
         (output
          (call-with-output-string
            (lambda (port)
              (parameterize ((current-build-output-port port))
                (guard (c ((store-protocol-error? c)
                           (set! failure (store-protocol-error-message c))))
                  (build-derivations store (list drv)))))))
         (valid? (valid-path? store out))
         (ok? (case expected
                ((valid) (and (not failure) valid?))
                ((refused) (and failure (not valid?)))
                (else (and failure (not valid?)
                           (or (string-contains output expected)
                               (string-contains failure expected))
                           #t)))))
    (unless ok?
      (set! failures (+ failures 1))
      (display output))
    (format #t "~a ~a: ~a~%" (if ok? "PASS" "FAIL")
            what (cond (failure failure) (valid? "valid") (else "not valid")))))

(define not-plain "should be a non-executable regular file")

(check "an ordinary file" "plain" "printf probe > $out\n" #f flat-hash 'valid)
(check "an executable file" "executable"
       (string-append "printf probe > $out\n" (program "chmod" "755" "$out"))
       #f flat-hash not-plain)
(check "a symbolic link" "link" (program "ln" "-s" stand-in "$out")
       #f flat-hash not-plain)
(check "a directory" "directory" (program "mkdir" "$out")
       #f flat-hash not-plain)
(check "a recursive executable file" "recursive-executable"
       (string-append "printf probe > $out\n" (program "chmod" "755" "$out"))
       #t executable-hash 'valid)
(check "a recursive symbolic link" "recursive-link"
       (program "ln" "-s" stand-in "$out") #t link-hash 'valid)
;; Last: a daemon which opens it does not come back.
;; Both daemons refuse this one before they look at what the output declares,
;; each in its own words.
(check "a named pipe" "pipe" (program "mkfifo" "$out")
       #f flat-hash 'refused)

(close-connection store)
(unless (zero? failures)
  (error "failed cases" failures))
(format #t "flat fixed outputs are plain files: PASS~%")
