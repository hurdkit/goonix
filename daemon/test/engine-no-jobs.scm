;; --max-jobs=0: nothing is built here, but substitutes still arrive.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (gcrypt hash)
             (srfi srfi-1) (srfi srfi-34))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(%graft? #f)
(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))
;; The daemon's own limit stays above zero, so only the client's zero holds its
;; builders back.
(define (client-without-jobs offload?)
  (let ((client (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options client #:use-substitutes? #t #:offload? offload?
                       #:substitute-urls (%test-substitute-urls)
                       #:max-build-jobs 0)
    client))
;; The builder fails, so only a substitute can realise the output.
(define (only-substitutable name)
  (let ((body (add-text-to-store store (string-append name ".sh") "exit 1\n")))
    (derivation store name shell (list "-e" body) #:sources (list shell body))))
;; with-derivation-substitute does not nest, as each use removes the files they
;; share: the first of DRVS uses it, the others add their narinfo to its nar.
(define (call-with-substitutes drvs thunk)
  (with-derivation-substitute (car drvs) "substituted\n"
    (let* ((directory (%substitute-directory))
           (hash (call-with-input-file (string-append directory "/example.nar")
                   port-sha256))
           (narinfos
            (map (lambda (drv)
                   (let ((file (string-append directory "/"
                                              (store-path-hash-part
                                               (derivation->output-path drv))
                                              ".narinfo")))
                     (call-with-output-file file
                       (lambda (port)
                         (display ((@@ (guix tests) derivation-narinfo)
                                   drv #:sha256 hash)
                                  port)))
                     file))
                 (cdr drvs))))
      (dynamic-wind (const #t) thunk
                    (lambda () (for-each delete-file narinfos))))))
(define (all-valid? client drvs)
  (every (lambda (drv) (valid-path? client (derivation->output-path drv))) drvs))
;; Call THUNK; a refusal by the daemon ends the test with its message.
(define (realise what thunk)
  (guard (condition ((store-protocol-error? condition)
                     (error what (store-protocol-error-message condition))))
    (thunk)))
(for-each
 (lambda (offload? label)
   (let ((client (client-without-jobs offload?)))
     (for-each
      (lambda (names)
        (let ((drvs (map (lambda (name)
                           (only-substitutable
                            (string-append "no-jobs-" name "-" label)))
                         names)))
          (call-with-substitutes drvs
            (lambda ()
              (realise "no substitutes with no build jobs"
                (lambda ()
                  (build-things client (map derivation->output-path drvs))))))
          (unless (all-valid? client drvs)
            (error "substitutes did not arrive with no build jobs" label names))))
      '(("single") ("one" "two" "three")))
     (close-connection client)
     (format #t "no build jobs, store paths ~a: PASS~%" label)))
 '(#t #f) '("offload" "no-offload"))
;; A derivation job has to run to find its substitutes, and a derivation that
;; must be built here still is.  Any other builder is refused.
(define (writer name inputs env)
  (let ((body (add-text-to-store store (string-append name ".sh") "printf built > $out\n")))
    (derivation store name shell (list "-e" body) #:sources (list shell body)
                #:inputs (map (lambda (input) (derivation-input input '("out"))) inputs)
                #:env-vars env)))
(define (refusal client drv)
  (guard (condition ((store-protocol-error? condition)
                     (store-protocol-error-message condition)))
    (build-derivations client (list drv))
    #f))
(for-each
 (lambda (offload? label)
   (let* ((client (client-without-jobs offload?))
          (named (lambda (name) (string-append "no-jobs-" name "-" label)))
          (wanted (only-substitutable (named "drv")))
          (beside (only-substitutable (named "beside")))
          (input (only-substitutable (named "input")))
          (local (writer (named "local") (list input) '(("preferLocalBuild" . "1"))))
          (built (writer (named "built") '() '())))
     (call-with-substitutes (list wanted)
       (lambda ()
         (realise "no substitute of a derivation with no build jobs"
           (lambda () (build-derivations client (list wanted))))))
     (unless (all-valid? client (list wanted))
       (error "substitute of a derivation did not arrive with no build jobs" label))
     ;; A derivation built here, whose input is substituted, and a
     ;; substituted one beside it in the same request.
     (call-with-substitutes (list input beside)
       (lambda ()
         (realise "no local build beside a substitute with no build jobs"
           (lambda () (build-derivations client (list local beside))))))
     (unless (all-valid? client (list input local beside))
       (error "local build or substitute missing with no build jobs" label))
     (let ((message (refusal client built)))
       (unless (and message (string-contains message "unable to start any build"))
         (error "builder was not refused with no build jobs" label message)))
     (when (valid-path? client (derivation->output-path built))
       (error "built with no build jobs" label))
     (close-connection client)
     (format #t "no build jobs, derivations ~a: PASS~%" label)))
 '(#t #f) '("offload" "no-offload"))
(close-connection store)
