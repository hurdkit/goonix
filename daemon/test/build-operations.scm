;; With the shell from the test seed, count builder invocations without
;; relying on the order or the timing of the trace messages.
(use-modules (guix store) (guix derivations)
             (guix remote-procedures) (guix serialization)
             ((guix hash) #:select (file-hash*))
             (gcrypt hash) (rnrs bytevectors) (srfi srfi-34)
             (ice-9 format) (ice-9 textual-ports) (ice-9 ftw) (ice-9 regex)
             (sqlite3))

(define check-mode (build-mode check))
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

;; Before protocol 1.97, the client wrote the core count as an integer.
(define (end-of-work port)
  (force-output port)
  (let loop ()
    (case (read-int port)
      ((#x6f6c6d67) (display (read-maybe-utf8-string port)) (loop))
      ((#x616c7473) #t)
      ((#x63787470) (error "daemon error" (read-maybe-utf8-string port)))
      (else (error "unexpected reply")))))

(check 'legacy-cores
  (lambda ()
    (let ((port (socket PF_UNIX SOCK_STREAM 0))
          (drv (recipe "legacy-cores" "printf %s \"$NIX_BUILD_CORES\" > \"$out\"")))
      (dynamic-wind
        (lambda () (connect port AF_UNIX socket-name))
        (lambda ()
          (write-int %worker-magic-1 port)
          (force-output port)
          (unless (= %worker-magic-2 (read-int port)) (error "bad greeting"))
          (read-int port)
          (for-each (lambda (n) (write-int n port)) '(#x160 0 1))
          (end-of-work port)
          ;; Explicitly override the jobs field to isolate the core count.
          (for-each (lambda (n) (write-int n port))
                    '(19 0 0 0 0 1 0 0 0 0 0 7 0 1))
          (write-string "build-max-jobs" port)
          (write-string "1" port)
          (end-of-work port)
          (write-int 9 port)
          (write-string-list (list (derivation-file-name drv)) port)
          (write-int 0 port)
          (end-of-work port)
          (and (= 1 (read-int port))
               (registered? drv)
               (let ((cores (contents (derivation->output-path drv))))
                 (format #t "legacy cores ~s~%" cores)
                 (equal? cores "7"))))
        (lambda () (close-port port))))))

(check 'lose-logs
  (lambda ()
    (rounds 1)
    (let* ((drv (recipe "lose-logs" "echo output >&2; printf probe > \"$out\""))
           (name (basename (derivation-file-name drv)))
           (stem (string-append (getenv "GUIX_LOG_DIRECTORY")
                                "/drvs/" (string-take name 2) "/" (string-drop name 2))))
      (build-derivations store (list drv))
      (and (registered? drv)
           (equal? (contents (derivation->output-path drv)) "probe")
           (not (file-exists? stem))
           (not (file-exists? (string-append stem ".gz")))
           (not (file-exists? (string-append stem ".bz2")))))))

(define (with-db proc)
  (let ((db (sqlite-open (string-append (getenv "GUIX_DATABASE_DIRECTORY")
                                       "/db.sqlite"))))
    (dynamic-wind (const #t) (lambda () (proc db)) (lambda () (sqlite-close db)))))

(define (items name)
  (scandir (%store-prefix) (lambda (item)
                             (or (string-suffix? (string-append "-" name) item)
                                 (string-suffix? (string-append "-" name "-lib") item)))))

;; Check all three tables even if cleanup has already removed the files.
(define (unpublished? name)
  (with-db
   (lambda (db)
     (let ((stmt (sqlite-prepare db
                   "select count(*) from
                      (select path from ValidPaths
                       union all select path from GoonixBuildRecords
                       union all select path from GoonixChoices)
                    where path glob ? or path glob ?")))
       (dynamic-wind
         (const #t)
         (lambda ()
           (sqlite-bind-arguments stmt (string-append "*-" name)
                                       (string-append "*-" name "-lib"))
           (zero? (vector-ref (sqlite-step stmt) 0)))
         (lambda () (sqlite-finalize stmt)))))))

(define (failure-message drv)
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-derivations store (list drv))
    #f))

;; A changing output must fail the build without making the first result
;; valid.  An explicit check of a content output would keep both results.
(define (different-rounds name . options)
  (rounds 2)
  (let* ((marker (string-append fixture "/" name))
         (drv (apply recipe name
                     "printf x >> \"$marker\"; printf %s \"$(< \"$marker\")\" > \"$out\""
                     #:env-vars (list (cons "marker" marker)) options))
         (message (failure-message drv)))
    (format #t "rounds ~a ~s ~s~%" name (contents marker) message)
    (and (equal? (contents marker) "xx") message
         (if (null? options) (not (registered? drv)) (unpublished? name)))))

(check 'different-rounds (lambda () (different-rounds "different-rounds")))
(check 'repeat-content (lambda () (different-rounds "rounds-ca" #:addressing 'content)))
(check 'discarded-content (lambda () (null? (items "rounds-ca"))))

(check 'agree
  (lambda ()
    (rounds 3)
    (let* ((marker (string-append fixture "/agree"))
           (drv (recipe "agree" "printf x >> \"$marker\"; printf same > \"$out\""
                        #:env-vars (list (cons "marker" marker))))
           (output (call-with-output-string
                     (lambda (port)
                       (parameterize ((current-build-output-port port))
                         (build-derivations store (list drv)))))))
      (and (registered? drv) (equal? (contents marker) "xxx")
           (equal? (contents (derivation->output-path drv)) "same")
           (= 1 (length (list-matches "@ build-succeeded " output)))))))

(check 'two-content-outputs
  (lambda ()
    (define (make name)
      (recipe name "printf lib > \"$lib\"; printf %s \"$lib\" > \"$out\""
              #:outputs '("lib" "out") #:addressing 'content))
    (rounds 1)
    (let ((good (make "complete-ca")) (bad (make "partial-ca")))
      (build-derivations store (list good))
      (format #t "good ~s~%" (items "complete-ca"))
      ;; Stop the second output in either order.  Only the new store made
      ;; for this test has the trigger.
      (with-db
       (lambda (db)
         (sqlite-exec db
          "create trigger stop_second before insert on ValidPaths
             when (new.path glob '*-partial-ca' or new.path glob '*-partial-ca-lib')
              and exists (select 1 from ValidPaths
                            where path glob '*-partial-ca' or path glob '*-partial-ca-lib')
             begin select raise(abort,'second output refused'); end;")))
      (let ((message (failure-message bad)))
        (and (= 2 (length (items "complete-ca")))
             (valid-path? store (realised-output-path store good "out"))
             (valid-path? store (realised-output-path store good "lib"))
             message (string-contains message "second output refused")
             (unpublished? "partial-ca")
             (null? (items "partial-ca")))))))

;; Log the substituter's queries, including an allowed request as a control.
(define (asked? path)
  (let ((log (string-append fixture "/queries")))
    (and (file-exists? log) (string-contains (contents log) path))))

(define (client substitutes?)
  (let ((other (open-connection socket-name)))
    (set-build-options other #:use-substitutes? substitutes? #:offload? #f)
    other))

(define (output-query name mode allowed?)
  (let ((drv (recipe name "printf ok > \"$out\"" #:substitutable? allowed?))
        (other (client #t)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (build-derivations other (list drv) mode)
        (and (registered? drv)
             (eq? allowed? (and (asked? (derivation->output-path drv)) #t))))
      (lambda () (close-connection other)))))

(check 'allowed
  (lambda () (output-query "allowed" (build-mode normal) #t)))

(check 'local-only
  (lambda () (output-query "local-only" (build-mode normal) #f)))

(check 'repair-local
  (lambda () (output-query "repair-local" (build-mode repair) #f)))

(define (missing-query name mode enabled?)
  (let ((drv (string-append (%store-prefix) "/" (make-string 32 #\0)
                            "-" name ".drv"))
        (other (client enabled?)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (and (guard (c ((store-protocol-error? c) #t))
               (build-derivations other (list drv) mode)
               #f)
             (eq? enabled? (and (asked? drv) #t))))
      (lambda () (close-connection other)))))

(check 'missing-normal
  (lambda () (missing-query "missing-normal" (build-mode normal) #t)))

(check 'missing-disabled
  (lambda () (missing-query "missing-disabled" (build-mode normal) #f)))

(check 'missing-repair
  (lambda () (missing-query "missing-repair" (build-mode repair) #t)))

(check 'missing-check
  (lambda () (missing-query "missing-check" check-mode #t)))

(check 'missing-reference
  (lambda ()
    (and (missing-query "with-ref" (build-mode normal) #t)
         (asked? "-with-ref.drv-input"))))

(define (cached name mode ready?)
  (let* ((marker (string-append fixture "/" name))
         (drv (recipe name "printf x >> \"$marker\"; printf data > \"$out\""
                      #:env-vars (list (cons "marker" marker))))
         (path (derivation->output-path drv)))
    (when ready? (build-derivations store (list drv)))
    (with-db
      (lambda (db)
        (let ((stmt (sqlite-prepare db "insert into FailedPaths values (?,1)")))
          (dynamic-wind (const #t)
                        (lambda () (sqlite-bind-arguments stmt path) (sqlite-step stmt))
                        (lambda () (sqlite-finalize stmt))))))
    (let ((failed? (guard (c ((store-protocol-error? c) #t))
                     (build-derivations store (list drv) mode)
                     #f)))
      (and failed? (if ready? (equal? "x" (contents marker))
                       (not (file-exists? marker)))))))

(check 'cached-normal
  (lambda () (cached "cached-normal" (build-mode normal) #f)))

(check 'cached-check
  (lambda () (cached "cached-check" check-mode #t)))

(check 'cached-repair
  (lambda () (cached "cached-repair" (build-mode repair) #f)))

(define (substitute-trace name enabled? level)
  (let ((other (client #t))
        (item (string-append (%store-prefix) "/" (make-string 32 #\0) "-" name)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (set-build-options other #:print-build-trace enabled?
                           #:build-verbosity level #:offload? #f)
        (let ((log (call-with-output-string
                     (lambda (port)
                       (parameterize ((current-build-output-port port))
                         (guard (c ((store-protocol-error? c) #t))
                           (build-things other (list item))))))))
          (and (asked? (string-append "substitute " item))
               (eq? enabled? (and (string-contains log "@ substituter-started ") #t))
               (eq? enabled? (and (string-contains log "@ substituter-failed ") #t)))))
      (lambda () (close-connection other)))))

(check 'trace-off
  (lambda () (substitute-trace "trace-off" #f 0)))

(check 'trace-on
  (lambda () (substitute-trace "trace-on" #t 3)))

(check 'repair-closure
  (lambda ()
    (let* ((leaf (add-text-to-store store "leaf" "original"))
           (middle (add-text-to-store store "middle" leaf (list leaf)))
           (drv (derivation store "closure" shell
                            (list "-ec" "printf %s \"$middle\" > \"$out\"")
                            #:sources (list shell middle)
                            #:env-vars (list (cons "middle" middle))))
           (out (derivation->output-path drv)))
      (build-derivations store (list drv))
      (chmod leaf #o644)
      (call-with-output-file leaf (lambda (p) (display "changed" p)))
      (chmod leaf #o444)
      (and (member middle (references store out))
           (member leaf (references store middle))
           (guard (c ((store-protocol-error? c) #t))
             (build-derivations store (list drv) (build-mode repair))
             #f)))))

(check 'repair-producer
  (lambda ()
    (rounds 1)
    (let* ((child (recipe "needed" "printf needed > \"$out\""))
           (other (recipe "unused" "printf unused > \"$out\""))
           (path (derivation->output-path child))
           (unused (derivation->output-path other))
           (parent (recipe "parent" "printf %s \"$child\" > \"$out\""
                           #:inputs (map derivation-input (list child other))
                           #:env-vars (list (cons "child" path)))))
      (build-derivations store (list parent))
      (for-each (lambda (item)
                  (chmod item #o644)
                  (call-with-output-file item (lambda (p) (display "changed" p)))
                  (chmod item #o444))
                (list path unused))
      (build-derivations store (list parent) (build-mode repair))
      (and (equal? "needed" (contents path))
           (equal? "changed" (contents unused))))))

(close-connection store)
(exit (if (zero? failures) 0 1))
