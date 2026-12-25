;; The failures error-text.sh provokes.  What each says to the client is
;; checked here; the lines that the build's log has to hold are written to the
;; file "expected", for the script to look for.
(use-modules (guix derivations) (guix store) (guix ca) (guix base16)
             (gcrypt hash) (rnrs bytevectors) (ice-9 ftw) (ice-9 match)
             (srfi srfi-34))

(define root (getenv "GOONIX_ERROR_ROOT"))
(define url "http://127.0.0.1:9")
(define store #f)
(define (connect!)
  (set! store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
  (set-build-options store #:use-substitutes? #t #:max-build-jobs 1
                     #:print-build-trace #t #:substitute-urls (list url)))
(connect!)
(define shell (add-to-store store "error-shell" #t "sha256"
                            (getenv "GOONIX_SHELL_SOURCE")))
(define failures 0)

(define (message-of thunk)
  "Return the message of the refusal of THUNK's request, #f if it succeeded."
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (thunk)
    #f))

(define (report ok? label got)
  (if ok?
      (format #t "PASS client: ~a~%" label)
      (begin
        (set! failures (+ 1 failures))
        (format #t "FAIL client: ~a: got ~s~%" label got))))

(define (check label wanted thunk)
  (let ((got (message-of thunk)))
    (report (equal? got wanted) label got)))

(define (hex text)
  (bytevector->base16-string (string->utf8 text)))

(define expected (open-output-file (string-append root "/expected")))

(define (offer . lines)
  "Set what the cache answers the next graph query with."
  (call-with-output-file (string-append root "/reply")
    (lambda (port)
      (format port "goonix-records 1~%~{~a~%~}" lines))))

(define (resolved-form name original)
  "The resolved form of the derivation NAME, which its first build wrote."
  (match (scandir (%store-prefix)
                  (lambda (entry)
                    (and (string-suffix? (string-append "-" name ".drv") entry)
                         (not (string=? entry (basename original))))))
    ((entry) (string-append (%store-prefix) "/" entry))))

(define (refused name signature message)
  "Build a derivation whose builder fails, then build it again, with a cache
that now offers a record of it with SIGNATURE.  The record is refused with
MESSAGE and the build goes on without the cache."
  (let* ((marker (string-append root "/" name "-may-build"))
         (drv (derivation store name shell
                          `("-c" ,(string-append "test -e " marker
                                                 " && echo built > \"$out\""))
                          #:sources (list shell) #:addressing 'content))
         (file (derivation-file-name drv)))
    ;; The first build leaves the resolved derivation and no output.
    (offer "0" "0")
    ;; Which derivation the message names, the one asked for or its resolved
    ;; form, is not what this test is about.
    (let ((got (message-of (lambda () (build-derivations store (list drv))))))
      (report (and (string? got) (string-prefix? "build of `" got)
                   (string-suffix? (string-append name ".drv' failed") got))
              (string-append "the first build of " name) got))
    (let ((resolved (resolved-form name file)))
      (call-with-output-file marker (const #t))
      (apply offer
             `("1"
               ,@(map hex (list (bytevector->base16-string (file-sha256 resolved))
                                resolved "out"
                                (string-append (%store-prefix) "/"
                                               (make-string 32 #\0) "-" name)
                                "error-text" "0" signature))
               "0"))
      (format expected "goonix: graph cache for `~a': answer refused: ~a~%"
              file message)
      (build-derivations store (list drv)))))

(refused "error-signature-encoding" "!!!!"
         "goonix: record signature is not valid base64 (alphabet)")
(refused "error-signature-refused" (getenv "GOONIX_BAD_SIGNATURE_BASE64")
         (getenv "GOONIX_REFUSAL"))
(close-port expected)

(let* ((drv (derivation store "error-build" shell '("-c" "exit 1")
                        #:sources (list shell)))
       (file (derivation-file-name drv)))
  (check "a failed build"
         (string-append "build of `" file "' failed")
         (lambda () (build-derivations store (list drv)))))

(let ((missing (string-append (%store-prefix) "/" (make-string 32 #\0)
                              "-error-missing")))
  (check "a path that is not valid"
         (string-append "path `" missing "' is not valid")
         (lambda () (query-path-info store missing))))

(close-connection store)
(exit (if (zero? failures) 0 1))
