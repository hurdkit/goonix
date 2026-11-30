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
(use-modules (guix store) (guix derivations) (guix tests)
             (guix base32) (guix base64) (guix pki)
             ((guix serialization) #:select (write-file))
             (gcrypt hash) (gcrypt pk-crypto)
             (gnu packages bootstrap)
             (web server) (web request) (web response) (web uri)
             (rnrs bytevectors) (rnrs io ports)
             (ice-9 match) (ice-9 threads)
             (srfi srfi-1) (srfi srfi-34))

(define (touch file)
  (call-with-output-file file (const #t)))

(define* (wait-for file #:optional (limit 120))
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
  (define (stamp what)
    (format #t "  ~a: ~a~%" what (current-time)))

  (define store (connect #f))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" "x86_64-linux")))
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
            (wait-for (string-append gate "/termed") 30)))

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
        (expect "the path is valid with its hash"
                 (guard (c (#t #f))
                   (and (valid-path? store path)
                        (bytevector=? (path-info-hash
                                       (query-path-info store path))
                                      hash))))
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

(match (command-line)
  ((_ "serve" directory port-file gate)
   (serve directory port-file gate))
  ((_ "run" directory url keys gate tag name)
   (run directory url keys gate tag name)))
