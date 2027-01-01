;; Run with store-operations.sh.  Report each failure even when more
;; than one request has a different result.
(use-modules (guix store) (guix serialization) (guix remote-procedures)
             ((rnrs io ports) #:select (put-bytevector open-bytevector-output-port
                                       call-with-bytevector-output-port
                                       open-bytevector-input-port))
             (ice-9 format) (ice-9 ftw) (srfi srfi-11) (srfi srfi-34) (sqlite3))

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

(check 'reserve
  (lambda ()
    (let ((path (string-append (getenv "GUIX_DATABASE_DIRECTORY") "/reserved")))
      (and (file-exists? path)
           (= #o600 (stat:perms (stat path)))
           (= (* 8 1024 1024) (stat:size (stat path)))
           (let ((other (open-connection socket-name #:reserve-space? #f)))
             (close-connection other)
             (not (file-exists? path)))
           (begin (close-connection (open-connection socket-name))
                  (= (* 8 1024 1024) (stat:size (stat path))))))))

(check 'export-unknown-hash
  (lambda ()
    (let ((path (add-text-to-store store "export" "file")))
      (define (archive)
        (call-with-bytevector-output-port
          (lambda (port) (export-paths store (list path) port #:sign? #f))))
      (let ((expected (archive)))
        (sql "update ValidPaths set hash=? where path=?"
             (string-append "sha256:" (make-string 64 #\0)) path)
        (equal? expected (archive))))))

(check 'unknown-hash
  (lambda ()
    (let* ((path (add-text-to-store store "unknown" "contents"))
           (before (query-path-hash store path)))
      (sql "update ValidPaths set hash=?,narSize=NULL where path=?"
           (string-append "sha256:" (make-string 64 #\0)) path)
      (and (verify-store store #:check-contents? #t)
           (positive? (path-info-nar-size (query-path-info store path)))
           (equal? before (query-path-hash store path))))))

(check 'import-deriver
  (lambda ()
    (let ((path (add-text-to-store store "archive" "contents"))
          (drv (item "absent.drv")))
      (sql "update ValidPaths set deriver=? where path=?" drv path)
      (let ((archive (call-with-bytevector-output-port
                       (lambda (port) (export-paths store (list path) port)))))
        (define (restore)
          (and (equal? (delete-paths store (list path)) (list path))
               (equal? (import-paths store (open-bytevector-input-port archive))
                       (list path))))
        (and (equal? drv (path-info-deriver (query-path-info store path)))
             (restore)
             (not (path-info-deriver (query-path-info store path)))
             (begin (put-file drv "producer") (register drv) (restore))
             (equal? drv (path-info-deriver (query-path-info store path))))))))

(check 'verify-non-store
  (lambda ()
    (let ((path (string-append state "/unrelated")))
      (put-file path "leave alone")
      (register path)
      (and (verify-store store)
           (file-exists? path)
           (not (sql "select 1 from ValidPaths where path=?" path))))))

(check 'verify-continue
  (lambda ()
    (let ((bad (item "bad-hash"))
          (next (item "next")))
      (put-file bad "first")
      (put-file next "second")
      (register bad)
      (register next)
      (sql "update ValidPaths set hash='invalid' where path=?" bad)
      (sql "update ValidPaths set narSize=NULL where path=?" next)
      (dynamic-wind
        (const #t)
        (lambda ()
          (and (not (verify-store store #:check-contents? #t))
               (positive? (path-info-nar-size (query-path-info store next)))))
        (lambda ()
          (sql "update ValidPaths set hash=? where path=?"
               (string-append "sha256:" (make-string 64 #\0)) bad))))))

(check 'known-hash-mismatch
  (lambda ()
    (let ((path (item "changed")))
      (put-file path "changed contents")
      (register path)
      (sql "update ValidPaths set hash=? where path=?"
           (string-append "sha256:" (make-string 64 #\1)) path)
      (and (not (verify-store store #:check-contents? #t))
           (guard (c ((store-protocol-error? c) #t))
             (call-with-bytevector-output-port
               (lambda (port) (export-paths store (list path) port #:sign? #f)))
             #f)))))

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

(check 'stale-auto
  (lambda ()
    (let* ((auto (string-append state "/gcroots/auto"))
           (target (string-append state "/gone"))
           (dangling (string-append state "/dangling"))
           (direct (string-append state "/gcroots/manual"))
           (links (lambda () (scandir auto (lambda (s) (not (member s '("." ".."))))))))
      (symlink target direct)
      (add-indirect-root store target)
      (symlink (item "not-yet-built") dangling)
      (add-indirect-root store dangling)
      (and (= 2 (length (links)))
           (begin (find-roots store) (= 1 (length (links))))
           (equal? (readlink (string-append auto "/" (car (links)))) dangling)
           (equal? (readlink direct) target)))))

(check 'permanent-root-siblings
  (lambda ()
    (let* ((path (item "permanent"))
           (lock (string-append path ".lock"))
           (dir (string-append path ".chroot")))
      (put-file path "keep")
      (register path)
      (symlink path (string-append state "/gcroots/permanent"))
      (put-file lock "")
      (mkdir dir)
      (let* ((before (dead-paths store))
             (deleted (collect-garbage store)))
        (and (member lock before) (member dir before)
             (member lock deleted) (member dir deleted)
             (not (file-exists? lock)) (not (file-exists? dir))
             (valid-path? store path) (file-exists? path))))))

(check 'temporary-root-siblings
  (lambda ()
    (let* ((other (open-connection socket-name))
           (path (item "building"))
           (lock (string-append path ".lock"))
           (dir (string-append path ".chroot")))
      (dynamic-wind
        (const #t)
        (lambda ()
          (add-temp-root other path)
          (put-file lock "")
          (mkdir dir)
          (let* ((before (dead-paths store))
                 (deleted (collect-garbage store)))
            (and (not (member lock before)) (not (member dir before))
                 (not (member lock deleted)) (not (member dir deleted))
                 (file-exists? lock) (file-exists? dir))))
        (lambda () (close-connection other))))))

(define (request minor test)
  (let ((port (socket PF_UNIX SOCK_STREAM 0)))
    (dynamic-wind
      (lambda () (connect port AF_UNIX socket-name))
      (lambda ()
        (write-int %worker-magic-1 port)
        (force-output port)
        (unless (= (read-int port) %worker-magic-2) (error "bad greeting"))
        (read-int port)
        (write-int (+ #x100 minor) port)
        (unless (eq? #t (answer port minor)) (error "greeting refused"))
        (test port))
      (lambda () (close-port port)))))

(check 'old-error
  (lambda ()
    (request 7
      (lambda (port)
        ;; Make a symlink fail, then ask for another result.  An extra
        ;; status after the error would precede the next frame.
        (write-int 12 port)
        (write-string (string-append "/" (make-string 8192 #\a)) port)
        (let ((reply (answer port 7)))
          (write-int 1 port)
          (write-string (item "unavailable") port)
          (force-output port)
          (let ((frame (read-int port)))
            (and (string? reply) (= frame #x616c7473) (= 0 (read-int port)))))))))

(define (gc-request port ignore)
  (for-each (lambda (n) (write-int n port)) (list 20 1 0 ignore))
  (write-long-long (- (expt 2 64) 1) port)
  (write-int 0 port))

(check 'old-gc
  (lambda ()
    (request 4
      (lambda (port)
        ;; Send in one write so a buffered reader sees the whole packet.
        ;; The two sync requests take the place of fields added in 1.5.
        (put-bytevector port
          (call-with-values open-bytevector-output-port
            (lambda (packet get)
              (gc-request packet 0)
              (for-each (lambda (n) (write-int n packet)) '(13 13 1))
              (write-string (item "unavailable") packet)
              (get))))
        (and (eq? #t (answer port 4))
             (list? (read-string-list port))
             (zero? (read-long-long port))
             (zero? (read-long-long port))
             (eq? #t (answer port 4))
             (= 1 (read-int port))
             (eq? #t (answer port 4))
             (= 1 (read-int port))
             (eq? #t (answer port 4))
             (zero? (read-int port)))))))

(check 'gc-flag
  (lambda ()
    (request 7
      (lambda (port)
        (gc-request port 2)
        (write-int 0 port)
        (write-int 0 port)
        (let ((reply (answer port 7)))
          (and (string? reply) (string-contains reply "ignore liveness")))))))

(define candidates (list (item "first") (item "second")))
(set-build-options store #:use-substitutes? #t)

(check 'substitutable-order
  (lambda () (equal? candidates (substitutable-paths store candidates))))

(check 'info-order
  (lambda ()
    (let ((infos (substitutable-path-info store candidates)))
      (equal? candidates (map substitutable-path infos)))))

(check 'info-references
  (lambda ()
    (let ((infos (substitutable-path-info store candidates)))
      (equal? (list candidates candidates) (map substitutable-references infos)))))

(define (option name value)
  (let ((port (store-connection-socket store)))
    (for-each (lambda (n) (write-int n port)) '(19 0 0 0 0 0 0 0 0 1 1))
    (write-string name port)
    (write-string value port)
    (eq? #t (answer port 100))))

(check 'sync-before-registering
  (lambda ()
    (define (count)
      (stat:size (stat (string-append (getenv "TEST_DIRECTORY") "/sync"))))
    (and (zero? (count))
         (option "sync-before-registering" "true")
         (add-text-to-store store "with-sync" "one")
         (= 1 (count))
         (add-text-to-store store "with-sync" "one")
         (= 1 (count))
         (option "sync-before-registering" "false")
         (add-text-to-store store "without-sync" "two")
         (= 1 (count)))))

(check 'empty-override
  (lambda ()
    ;; The local test client is trusted, so name the override explicitly.
    (define (override urls)
      (and (option "untrusted-substitute-urls" urls) (substitute-urls store)))
    (and (equal? '("file:///custom") (override "file:///custom"))
         (equal? '("file:///offline") (override "")))))

;; A second name outside the store keeps the link count at two until
;; deletion.  Only a sweep can collect a short name, since an explicit
;; deletion request must contain strictly valid store paths.
(check 'gc-shared
  (lambda ()
    ;; Exclude debris from earlier cases from the number of bytes freed.
    (collect-garbage store)
    (let* ((file (string-append (%store-prefix) "/short"))
           (dir (item "shared-dir"))
           (inner (string-append dir "/inner")))
      (mkdir dir)
      (put-file file "one")
      (put-file inner "two")
      (link file (string-append (getenv "TEST_DIRECTORY") "/file"))
      (link inner (string-append (getenv "TEST_DIRECTORY") "/inner"))
      (let-values (((paths freed) (collect-garbage store)))
        (and (member file paths) (member dir paths) (= 6 freed))))))

(check 'gc-no-deduplication
  (lambda ()
    (let ((path (item "shared-file")))
      (put-file path "three")
      (link path (string-append (getenv "TEST_DIRECTORY") "/shared-file"))
      (register path)
      (and (option "auto-optimise-store" "false")
           (let-values (((paths freed) (delete-paths store (list path))))
             (and (option "auto-optimise-store" "true")
                  (member path paths) (zero? freed)))))))

(check 'specific-unregistered
  (lambda ()
    (let ((path (item "interrupted")))
      (put-file path "partial")
      (and (not (valid-path? store path))
           (equal? (delete-paths store (list path)) (list path))
           (not (file-exists? path))))))

(check 'specific-absent
  (lambda ()
    (let ((path (item "never-made")))
      (and (null? (delete-paths store (list path)))
           (begin (register path)
                  (null? (delete-paths store (list path))))
           (not (valid-path? store path))))))

(check 'specific-active
  (lambda ()
    (let* ((other (open-connection socket-name))
           (held (item "held"))
           (lock (string-append held ".lock"))
           (dead (item "abandoned")))
      (dynamic-wind
        (const #t)
        (lambda ()
          (add-temp-root other held)
          (put-file lock "")
          (put-file dead "old")
          ;; The collector visits the set in path order, so it removes
          ;; the abandoned file before it comes to the active lock.
          (and (guard (c ((store-protocol-error? c)
                          (string-contains (store-protocol-error-message c)
                                           "still alive")))
                 (delete-paths store (list lock dead dead))
                 #f)
               (not (file-exists? dead)) (file-exists? lock)))
        (lambda () (close-connection other))))))

(check 'directory-time
  (lambda ()
    (let* ((dir (string-append (getenv "TEST_DIRECTORY") "/source"))
           (data (make-string 10000 #\x)))
      (mkdir dir)
      (put-file (string-append dir "/a") data)
      (put-file (string-append dir "/b") data)
      (let ((path (add-to-store store "duplicate" #t "sha256" dir)))
        (and (= (stat:ino (stat (string-append path "/a")))
                (stat:ino (stat (string-append path "/b"))))
             (= #o555 (stat:perms (stat path)))
             (= 1 (stat:mtime (stat path))))))))

(close-connection store)
(exit (if (zero? failures) 0 1))
