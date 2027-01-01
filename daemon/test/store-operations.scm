;; Run with store-operations.sh.  Report each failure even when more
;; than one request has a different result.
(use-modules (guix store) (guix serialization)
             (ice-9 format) (srfi srfi-11) (srfi srfi-34) (sqlite3))

(sigaction SIGPIPE SIG_IGN)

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
(define state (getenv "GUIX_STATE_DIRECTORY"))
(define database (string-append (getenv "GUIX_DATABASE_DIRECTORY") "/db.sqlite"))
(define (sql statement . args)
  (let ((db (sqlite-open database)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (let ((stmt (sqlite-prepare db statement)))
          (dynamic-wind
            (const #t)
            (lambda ()
              (apply sqlite-bind-arguments stmt args)
              (sqlite-step stmt))
            (lambda () (sqlite-finalize stmt)))))
      (lambda () (sqlite-close db)))))

(define (item name)
  (string-append (%store-prefix) "/" (make-string 32 #\0) "-" name))
(define (put-file path data)
  (call-with-output-file path (lambda (p) (display data p))))
(define (register path)
  (sql "insert into ValidPaths(path,hash,registrationTime) values (?,?,1)"
       path (string-append "sha256:" (make-string 64 #\0))))
(define store (open-connection socket-name))

;; Consume diagnostics before returning either success or an error string.
(define (answer port minor)
  (force-output port)
  (let loop ()
    (case (read-int port)
      ((#x6f6c6d67) (read-maybe-utf8-string port) (loop))
      ((#x616c7473) #t)
      ((#x63787470)
       (let ((message (read-maybe-utf8-string port)))
         (when (>= minor 8) (read-int port))
         message))
      (else (error "bad response frame")))))

(check 'zero-limit
  (lambda ()
    ;; Give the path no temporary root.  A positive limit would delete it.
    (let ((path (item "zero-limit")))
      (put-file path "keep me")
      (register path)
      (let-values (((paths freed) (collect-garbage store 0)))
        (and (null? paths) (zero? freed)
             (valid-path? store path) (file-exists? path)
             (member path (dead-paths store))
             (null? ((@@ (guix store) run-gc) store 1 '() 0)))))))

(check 'trash-names
  (lambda ()
    ;; Both basenames have the same tail and both directories are nonempty.
    (let ((paths (map (lambda (s) (string-append (%store-prefix) s))
                      '("/one" "/tne"))))
      (for-each (lambda (p)
                  (mkdir p)
                  (put-file (string-append p "/file") "contents"))
                paths)
      (let ((deleted (collect-garbage store)))
        (and (member (car paths) deleted) (member (cadr paths) deleted)
             (not (file-exists? (car paths)))
             (not (file-exists? (cadr paths))))))))

(check 'missing-on-disk
  (lambda ()
    (let ((drv (item "absent")))
      (register drv)
      (and (valid-path? store drv)
           (not (member drv (dead-paths store)))
           (begin (collect-garbage store) (valid-path? store drv))))))

(check 'failed-paths
  (lambda ()
    (let ((drv (item "outputs.drv")) (a (item "a"))
          (b (item "b")) (other (item "other")))
      (register drv)
      (sql "insert into DerivationOutputs select id,'out',? from ValidPaths where path=?" a drv)
      (sql "insert into DerivationOutputs select id,'doc',? from ValidPaths where path=?" b drv)
      (sql "insert into FailedPaths values (?,1),(?,1),(?,1)" a b other)
      (let* ((all (query-failed-paths store))
             (cleared (clear-failed-paths store (list drv)))
             (left (query-failed-paths store))
             (reset (clear-failed-paths store '("*")))
             (last (query-failed-paths store)))
        (and cleared reset (= 3 (length all)) (equal? left (list other))
             (null? last))))))

(check 'substitutable-path-info
  (lambda ()
    (let* ((client (open-connection socket-name))
           (port (store-connection-socket client)))
      (dynamic-wind
        (const #t)
        (lambda ()
          (write-int 21 port)
          (write-string (item "unknown") port)
          (and (eq? #t (answer port 100))
               (zero? (read-int port))
               (not (valid-path? client (item "unknown")))))
        (lambda () (close-connection client))))))

(check 'sync-with-gc
  (lambda ()
    (let* ((lock (string-append state "/gc.lock"))
           (port (store-connection-socket store)))
      (define (sync)
        (write-int 13 port)
        (let ((result (answer port 100)))
          (if (eq? result #t) (= (read-int port) 1) result)))
      (let ((ready? (sync)))
        (when (file-exists? lock)
          (rename-file lock (string-append state "/first-lock")))
        (mkdir lock)
        (let ((error (sync)))
          (rename-file lock (string-append state "/obstacle"))
          (and (eq? ready? #t) (string? error)
               (eq? #t (sync)) (file-exists? lock)))))))

(close-connection store)
(exit (if (zero? failures) 0 1))
