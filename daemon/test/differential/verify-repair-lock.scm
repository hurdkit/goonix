;; Regression: a verification of the store with repair repairs a valid path
;; that is missing, or drops it when nothing valid refers to it, and tells
;; the client, as C++ does; it neither stops the daemon nor is stopped when
;; another client connects while it runs (see verify-repair-lock.sh).
;;
;; Usage:
;;   verify-repair-lock.scm serve DIRECTORY PORT-FILE GATE
;;     Serve the files of DIRECTORY over HTTP on a free port of 127.0.0.1,
;;     written to PORT-FILE, and log each request.  While GATE/hold-NAME
;;     exists, a request for NAME waits, after creating GATE/held-NAME.
;;   verify-repair-lock.scm run DIRECTORY URL KEYS GATE TAG CASE
;;     Run CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one,
;;     with substitutes that it writes to DIRECTORY, served at URL and signed
;;     with the key pair in the directory KEYS; TAG names the store items.
;;     CASE is alone, rebuilt, unreferred, idle, concurrent, collector or
;;     sigterm.
;;
;; The sigterm case sends SIGTERM to the daemon before the post-repair
;; checks, so those checks cannot count on a daemon connection: the
;; Haskell daemon closes its listener and every session that holds no
;; work (the store and verifier connections alike, measured as Broken
;; pipe; a fresh connection is refused), while the C++ one keeps serving
;; from its per-client processes.  That check asks the daemon while its
;; connection answers and, when it is gone, prints the exception and
;; reads the store database's ValidPaths row -- the registry row that
;; valid-path? and query-path-info answer from in both daemons.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (guix base16) (guix base32) (guix base64) (guix config) (guix pki)
             ((guix serialization) #:select (write-file))
             (gcrypt hash) (gcrypt pk-crypto)
             (gnu packages bootstrap)
             (web server) (web request) (web response) (web uri)
             (rnrs bytevectors) (rnrs io ports)
             (ice-9 exceptions) (ice-9 match) (ice-9 threads)
             (sqlite3)
             (srfi srfi-1) (srfi srfi-34) (srfi srfi-35))

;; A write to a connection that the daemon closed has to fail with EPIPE, not
;; end this program, whatever it was started by.
(sigaction SIGPIPE SIG_IGN)

;; The errnos that mean the daemon connection is gone: a stopping daemon
;; closes the socket of an idle session, so the next write or read fails
;; with one of these (Broken pipe on the store connection after SIGTERM).
;; Nothing else is a lost connection: a protocol error, a wrong answer or a
;; bug in the client is not one, and must not be mistaken for one.
(define %connection-lost-errnos
  (list EPIPE ECONNRESET ENOTCONN ECONNABORTED ESHUTDOWN))

(define (connection-lost? c)
  "True when C is the system error of a connection that is gone."
  (guard (e (#t #f))
    (and (eq? (exception-kind c) 'system-error)
         (let ((errno (system-error-errno
                       (cons 'system-error (exception-args c)))))
           (and (memv errno %connection-lost-errnos) #t)))))

(define (exception-text c)
  "The text of the condition or exception C, for a failure message."
  (guard (e (#t (format #f "~s" c)))
    (cond ((store-connection-error? c)
           (format #f "failed to connect to `~a': ~a"
                   (store-connection-error-file c)
                   (strerror (store-connection-error-code c))))
          ((store-protocol-error? c)
           (format #f "~a (status ~a)"
                   (store-protocol-error-message c)
                   (store-protocol-error-status c)))
          ((eq? (exception-kind c) 'system-error)
           (match (exception-args c)
             ((origin message irritants errno)
              (format #f "~a: ~a (errno ~a)"
                      origin (apply format #f message irritants) errno))
             (_ (format #f "~s" c))))
          (else (format #f "~s" c)))))

;; The post-SIGTERM check: ask the daemon through QUERY, and only when its
;; connection is gone (connection-lost?) read the store registry through
;; REGISTRY instead, the row the daemon itself answers from (C++
;; local-store.cc, query-path-info).  Any other exception -- a protocol
;; error, a wrong answer, an unrelated bug -- is not a lost connection and
;; propagates, so the check fails instead of passing through the registry.
(define* (with-registry-when-connection-lost query registry #:optional notify)
  (guard (c ((connection-lost? c)
             (when notify (notify c))
             (registry)))
    (query)))

(define* (registered-hash path #:optional (database %store-database-directory))
  "The hash recorded for PATH in the store database at DATABASE, as
\"sha256:BASE16\", or #f when PATH is not registered valid.  It is the row
that valid-path? and query-path-info answer from (C++ local-store.cc,
query-path-info); a client reads it when no daemon connection is left to
ask, as after a SIGTERM that ended the daemon."
  (let ((db (sqlite-open (string-append database "/db.sqlite")
                         SQLITE_OPEN_READONLY)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (sqlite-exec db "PRAGMA busy_timeout = 30000;")
        (let ((stmt (sqlite-prepare db
                                    "SELECT hash FROM ValidPaths WHERE path = :path")))
          (dynamic-wind
            (const #t)
            (lambda ()
              (sqlite-bind-arguments stmt #:path path)
              (match (sqlite-step stmt)
                (#(hash) hash)
                (_ #f)))
            (lambda () (sqlite-finalize stmt)))))
      (lambda () (sqlite-close db)))))

(define* (registry-hash-matches? path expected
                                 #:optional (database %store-database-directory))
  "True when the store database at DATABASE records EXPECTED (a NAR hash
bytevector) for PATH."
  (let ((recorded (registered-hash path database)))
    (and recorded
         (string=? recorded
                   (string-append "sha256:" (bytevector->base16-string expected))))))

(define (touch file)
  (call-with-output-file file (const #t)))

(define* (wait-for file #:optional (limit 600))
  (let loop ((n 0))
    (cond ((file-exists? file) #t)
          ((> n (* limit 20)) #f)
          (else (usleep 50000) (loop (+ n 1))))))

(define (serve directory port-file gate)
  (let ((sock (socket PF_INET SOCK_STREAM 0)))
    (setsockopt sock SOL_SOCKET SO_REUSEADDR 1)
    (bind sock AF_INET INADDR_LOOPBACK 0)
    (listen sock 64)
    (call-with-output-file (string-append port-file ".new")
      (lambda (port)
        (format port "~a~%" (sockaddr:port (getsockname sock)))))
    (rename-file (string-append port-file ".new") port-file)
    (run-server
     (lambda (request body)
       (let* ((path (uri-path (request-uri request)))
              (name (basename path))
              (hold (string-append gate "/hold-" name))
              (file (string-append directory path)))
         (format #t "~a ~a~%" (request-method request) path)
         (force-output)
         (when (file-exists? hold)
           (touch (string-append gate "/held-" name))
           (format #t "held ~a~%" path)
           (force-output)
           (let loop ()
             (when (file-exists? hold)
               (usleep 50000)
               (loop)))
           (format #t "released ~a~%" path)
           (force-output))
         (if (and (not (string-contains path ".."))
                  (file-exists? file)
                  (not (file-is-directory? file)))
             (values (build-response
                      #:headers '((content-type application/octet-stream)))
                     (call-with-input-file file get-bytevector-all
                       #:binary #t))
             (values (build-response #:code 404) ""))))
     'http (list #:socket sock))))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define (read-key file)
  (call-with-input-file file (compose string->canonical-sexp get-string-all)))

(define (run directory url keys gate tag name)
  (define public-key (read-key (string-append keys "/signing-key.pub")))
  (define private-key (read-key (string-append keys "/signing-key.sec")))
  (define (signature text)
    (base64-encode
     (string->utf8
      (canonical-sexp->string
       (signature-sexp (bytevector->hash-data
                        (sha256 (string->utf8 text))
                        #:key-type (key-type public-key))
                       private-key public-key)))))
  (define (connect substitutes?)
    (let ((store (store-connection)))
      (set-build-options store #:use-substitutes? substitutes? #:offload? #f
                         #:substitute-urls (list url))
      store))
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  ;; An expectation whose answer comes from a daemon connection: if the
  ;; connection is gone the failure says so, with the exception's text,
  ;; instead of a silent NO.
  (define (expect-from-daemon what thunk)
    (guard (c (#t
               (set! failures (cons what failures))
               (format #t "  ~a: NO~%" what)
               (format #t "  ~a: ~a~%" what (exception-text c))
               #f))
      (let ((ok (thunk)))
        (expect what ok)
        ok)))
  (define (stamp what)
    (format #t "  ~a: ~a~%" what (current-time)))

  ;; The path is registered valid with the hash it had: asked of the daemon
  ;; while its connection answers, or read from the registry it answers from.
  (define (valid-with-hash-via-daemon)
    (and (valid-path? store path)
         (bytevector=? (path-info-hash (query-path-info store path)) hash)))
  (define (valid-with-hash-via-registry)
    (registry-hash-matches? path hash))
  ;; The hash check of the sigterm case: the daemon's answer while the
  ;; connection answers, and the registry row only when the connection is
  ;; gone.  Any other exception propagates: it is not a lost connection.
  (define (sigterm-valid-with-hash)
    (with-registry-when-connection-lost
      valid-with-hash-via-daemon
      valid-with-hash-via-registry
      (lambda (c)
        (format #t "  the store connection is gone after SIGTERM: ~a~%"
                (exception-text c)))))

  (define store (connect #f))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define builder
    (add-text-to-store store "verify-repair-lock-builder.sh"
                       "printf 'repaired %s\\n' \"$case\" > \"$out\"\n"))
  (define drv
    (derivation store (string-append "verify-repair-lock-" tag "-" name)
                shell (list "-e" builder)
                #:sources (list shell builder)
                #:env-vars `(("case" . ,name))))
  ;; Built without substitutes, so that the substituter has never looked
  ;; for it and caches nothing.
  (let ((other (connect #f)))
    (build-derivations other (list drv))
    (close-connection other))
  (define path (derivation->output-path drv))
  (define contents (call-with-input-file path get-string-all))
  (define hash (path-info-hash (query-path-info store path)))
  ;; A valid referrer: verification repairs a missing path only then; a
  ;; missing path without one is no longer valid after it.
  (define referred? (not (string=? name "unreferred")))
  (define referrer
    (and referred?
         (add-text-to-store store (string-append "verify-repair-lock-" tag "-"
                                                 name "-referrer")
                            path (list path))))

  ;; The substitute of PATH, as `guix publish' writes it.
  (define hash-part (store-path-hash-part path))
  (define nar (string-append directory "/" hash-part ".nar"))
  (call-with-output-file nar (lambda (port) (write-file path port)))
  (define nar-hash (call-with-input-file nar port-sha256))
  (unless (bytevector=? nar-hash hash)
    (error "the NAR's hash is not the registered one"))
  (let ((info (format #f "StorePath: ~a
NarHash: sha256:~a
NarSize: ~a
References: ~a
Deriver: ~a~%"
                      path (bytevector->nix-base32-string nar-hash)
                      (stat:size (stat nar))
                      (string-join (map basename (references store path)))
                      (basename (derivation-file-name drv)))))
    (call-with-output-file (string-append directory "/" hash-part ".narinfo")
      (lambda (port)
        (format port "~aSignature: 1;localhost;~a~%URL: ~a.nar~%Compression: none~%"
                info (signature info) hash-part))))
  (call-with-output-file (string-append directory "/nix-cache-info")
    (lambda (port)
      (format port "StoreDir: ~a~%WantMassQuery: 0~%Priority: 10~%"
              (%store-prefix))))

  ;; rebuilt: no substitute, so the repair builds the deriver again.
  (when (string=? name "rebuilt")
    (delete-file (string-append directory "/" hash-part ".narinfo")))

  ;; The substitute's narinfo is held until the late client has come; alone,
  ;; rebuilt and unreferred, the verification has the daemon to itself.
  (define hold? (member name '("idle" "concurrent" "collector" "sigterm")))
  (define held (string-append hash-part ".narinfo"))
  (when hold? (touch (string-append gate "/hold-" held)))
  (delete-file path)
  (when (file-exists? path) (error "the path is still there"))

  ;; idle: a client connected before, with a temporary root, doing nothing.
  (define idle
    (and (string=? name "idle")
         (let ((other (connect #f)))
           (add-text-to-store other (string-append "verify-repair-lock-" tag
                                                   "-idle")
                              "idle")
           other)))

  (define verifier (connect #t))
  (define verified 'pending)
  ;; What the daemon tells the client of the verification.
  (define messages "")
  (stamp "verification starts")
  (define verification
    (begin-thread
     (set! messages
       (call-with-output-string
         (lambda (port)
           (parameterize ((current-build-output-port port))
             (set! verified
               (guard (c (#t (list 'error c)))
                 (verify-store verifier #:repair? #t)))))))))
  (when hold?
    (unless (wait-for (string-append gate "/held-" held))
      (error "the verification never asked for the substitute"))
    (stamp "the verification waits for the substitute"))

  ;; concurrent, sigterm: a client that connects and adds a root now;
  ;; collector: one that asks for the dead paths, which takes the GC lock.
  (define late 'none)
  (define late-thread
    (and (member name '("concurrent" "collector" "sigterm"))
         (begin
           (set! late 'pending)
           (begin-thread
            (set! late
              (guard (c (#t (list 'error c)))
                (let ((other (connect #f)))
                  (if (string=? name "collector")
                      (dead-paths other)
                      (add-text-to-store other
                                         (string-append "verify-repair-lock-"
                                                        tag "-" name "-late")
                                         "late"))
                  (close-connection other)
                  'done)))))))
  (when late-thread
    (usleep 1000000)
    (stamp "a client connected meanwhile"))
  (when (string=? name "sigterm")
    (touch (string-append gate "/term"))
    (expect "the daemon was sent SIGTERM"
            (wait-for (string-append gate "/termed") 120)))

  (when hold?
    (delete-file (string-append gate "/hold-" held))
    (stamp "the substitute is served"))
  (join-thread verification (+ (current-time) 90) #f)
  (stamp "the verification is over or given up")
  (when late-thread (join-thread late-thread (+ (current-time) 30) #f))
  (format #t "  verification: ~s; late client: ~s~%" verified late)
  (format #t "  told the client:~%~{    ~a~%~}"
          (remove string-null? (string-split messages #\newline)))
  (expect "the verification ends" (boolean? verified))
  ;; verify-store returns true when no errors are left.
  (expect "the verification reports no errors left" (eq? verified #t))
  (if referred?
      (begin
        (expect "the path is back with its contents"
                 (and (file-exists? path)
                      (equal? (call-with-input-file path get-string-all)
                              contents)))
        ;; The daemon may be gone by now: the sigterm case sent SIGTERM just
        ;; before, and the Haskell daemon took its listener down and closed
        ;; every session that holds no work -- the store connection and the
        ;; verifier alike (measured: Broken pipe; a fresh connection gets
        ;; ECONNREFUSED).  The C++ daemon answers from its per-client
        ;; processes.  Ask the daemon while it answers; when its connection
        ;; is gone, say so with the exception's text and read the registry
        ;; row it would have answered from (C++ local-store.cc,
        ;; query-path-info) -- the same row valid-path? asks about.
        (expect-from-daemon
         "the path is valid with its hash"
         (lambda ()
           (if (string=? name "sigterm")
               (sigterm-valid-with-hash)
               (valid-with-hash-via-daemon))))
        ;; C++ verifyPath reports it at the error level, shown at every
        ;; verbosity.
        (expect "the client is told that the path disappeared"
                 (string-contains messages
                                  (string-append
                                   "path `" path "' disappeared, "
                                   "but it still has valid referrers!"))))
      (begin
        (expect "the missing path is no longer valid"
                (not (valid-path? store path)))
        (expect "the client is told that the path disappeared"
                (string-contains messages
                                 (string-append
                                  "path `" path "' disappeared, "
                                  "removing from database...")))))
  (when late-thread
    (expect "the client that connected meanwhile was served" (eq? late 'done)))
  (when idle
    (expect "the idle client is served"
            (guard (c (#t #f)) (valid-path? idle referrer)))
    (close-connection idle))
  (close-connection verifier)
  (close-connection store)
  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (exit (null? failures)))

;; Controls for the post-SIGTERM check, on a store database of this run:
;; the fallback happens only on a lost connection, never on another
;; exception, and a registry row that does not match the expected hash
;; fails.  No daemon is needed.  Usage: verify-repair-lock.scm controls
;; DIRECTORY
(define (controls directory)
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define database (string-append directory "/ctldb"))
  (unless (file-exists? directory) (mkdir directory))
  (unless (file-exists? database) (mkdir database))
  (define path (string-append directory "/store/control-path"))
  (define expected (make-bytevector 32 7))
  (let ((db (sqlite-open (string-append database "/db.sqlite"))))
    (sqlite-exec db "CREATE TABLE IF NOT EXISTS ValidPaths (id integer primary key autoincrement not null, path text unique not null, hash text not null, registrationTime integer not null, deriver text, narSize integer);")
    (sqlite-exec db
      (format #f "INSERT OR REPLACE INTO ValidPaths (path, hash, registrationTime, narSize)
VALUES (~s, ~s, 1, 1);" path
              (string-append "sha256:" (bytevector->base16-string expected))))
    (sqlite-close db))

  ;; The fallback fires on a lost connection and yields the registry answer.
  (expect "a lost connection falls back to the registry"
          (eq? 'registry
               (with-registry-when-connection-lost
                 (lambda ()
                   (throw 'system-error "fport_write" "~A"
                          (list "Broken pipe") (list EPIPE)))
                 (lambda () 'registry))))
  ;; An unexpected exception, with a correct registry row present, must
  ;; propagate: it is not a connection loss and must not be read from the
  ;; registry (a false pass otherwise).  The outcome is compared explicitly,
  ;; so a fallback that returned a truthy registry answer still fails.
  (let ((raised (condition (&store-protocol-error
                            (message "control: an unexpected protocol error")
                            (status 1)))))
    (let ((outcome
           (guard (c (#t (list 'propagated c)))
             (list 'fell-back
                   (with-registry-when-connection-lost
                     (lambda () (raise raised))
                     (lambda () (registry-hash-matches? path expected database)))))))
      (expect "unexpected exception propagates with a correct registry row"
              (and (pair? outcome)
                   (eq? (car outcome) 'propagated)
                   (eq? (cadr outcome) raised)))))
  (expect "unexpected system error (disk full) propagates"
          (let ((outcome
                 (guard (c (#t (list 'propagated c)))
                   (list 'fell-back
                         (with-registry-when-connection-lost
                           (lambda ()
                             (throw 'system-error "fport_write" "~A"
                                    (list "No space left on device") (list ENOSPC)))
                           (lambda () (registry-hash-matches? path expected database)))))))
            (and (pair? outcome)
                 (eq? (car outcome) 'propagated)
                 (eq? (exception-kind (cadr outcome)) 'system-error)
                 (not (connection-lost? (cadr outcome))))))
  ;; A registry row that does not match the expected hash fails.
  (let ((wrong (bytevector-copy expected)))
    (bytevector-u8-set! wrong 0 0)
    (expect "a registry row with another hash does not match"
            (not (registry-hash-matches? path wrong database))))
  (expect "the registry row matches the hash it records"
          (registry-hash-matches? path expected database))
  (expect "an unregistered path has no matching row"
          (not (registered-hash (string-append path "-absent") database)))
  (format #t "controls: ~a~%" (if (null? failures) "pass" "FAIL"))
  (exit (null? failures)))

(match (command-line)
  ((_ "serve" directory port-file gate)
   (serve directory port-file gate))
  ((_ "run" directory url keys gate tag name)
   (run directory url keys gate tag name))
  ((_ "controls" directory)
   (controls directory)))
