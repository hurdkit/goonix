;; A request that carries a store path refuses a string that is not one, and
;; refuses it as the C++ daemon does.  Both daemons must pass.  Each failed case
;; is printed, and the script fails at the end if there is any.
(use-modules (guix store) (guix serialization)
             (rnrs bytevectors) (rnrs io ports)
             (ice-9 match) (srfi srfi-34))

(setvbuf (current-output-port) 'line)
;; A daemon that ends a connection is one of the answers looked at.
(sigaction SIGPIPE SIG_IGN)

(define (connect)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:use-substitutes? #f)
    store))

(define process-stderr (@@ (guix store) process-stderr))

;; Send operation OP on STORE, its arguments written by WRITE-ARGUMENTS.  Return
;; the daemon's error message, or a list of what READ-REPLY reads.  DATA is the
;; port the daemon reads from or writes to during the request.
(define (send store op write-arguments read-reply data)
  (let ((port (store-connection-socket store)))
    (guard (c ((store-protocol-error? c) (store-protocol-error-message c))
              (else (format #f "the connection broke: ~s" c)))
      (write-int op port)
      (write-arguments port)
      (force-output port)
      (let loop ()
        (unless (process-stderr store data)
          (loop)))
      (list (read-reply port)))))

;; A connection for each request: the C++ daemon ends one on which it could not
;; read a request.
(define* (request op write-arguments
                  #:optional (read-reply (const #t)) data)
  (let* ((store (connect))
         (result (send store op write-arguments read-reply data)))
    (false-if-exception (close-connection store))
    result))

(define cases 0)
(define failures 0)

(define (check what expected result)
  (set! cases (+ cases 1))
  (unless (match expected
            ('invalid (and (string? result)
                           (string-contains result "is not a valid store path")))
            ('outside (and (string? result)
                           (string-contains result "is not in the store")))
            ('empty (member result '((0) (()))))
            ('accepted (pair? result))
            ('one (equal? result '(1)))
            ;; The answer to that request, or no connection left to ask on.
            ('answered-or-ended
             (or (equal? result '(0))
                 (and (string? result)
                      (string-prefix? "the connection broke" result))))
            (text (and (string? result) (string-contains result text))))
    (set! failures (+ failures 1))
    (format #t "FAIL ~a: expected ~a, got ~s~%" what expected result)))

(define zeros (make-string 32 #\0))
(define (in-store name) (string-append (%store-prefix) "/" name))
(define (item-name name) (in-store (string-append zeros "-" name)))
(define missing (item-name "missing"))  ;well formed, and not there

;; Not in the store: another directory, a second component, no name at all.
(define outside
  (list "/etc/passwd" (string-append missing "/second") (in-store "")))
;; In the store, but no item's name.
(define malformed
  (list (in-store "..") (in-store ".") (in-store ".links") (in-store "trash")
        (in-store "short-name") (in-store zeros) (item-name "")
        (item-name ".hidden") (item-name "a b") (item-name "a@b")
        (item-name "a\nb")))

;; Operation OP with the arguments (WRITE PATH PORT) writes, for every string.
(define* (check-paths name op write #:key (beyond 'invalid) (within 'invalid)
                      (reply (const #t)))
  (define (one expected)
    (lambda (path)
      (check (format #f "~a ~s" name path) expected
             (request op (lambda (port) (write path port)) reply))))
  (for-each (one beyond) outside)
  (for-each (one within) malformed))

;; The same request with a good path goes through: it is written as the daemon
;; expects it.
(define* (check-good name op write path #:optional (reply (const #t))
                     (expected 'accepted) data)
  (check (format #f "~a of a good path" name) expected
         (request op (lambda (port) (write path port)) reply data)))

(define store (connect))
(define real (add-text-to-store store "strict-paths" "here"))

;;;
;;; Lists of paths.
;;;

(define (path-list path port)
  (write-string-list (list path) port))

(define (collect action)
  (lambda (path port)
    (write-int action port)
    (write-string-list (list path) port)
    (write-int 0 port)                          ;ignore liveness
    (write-long-long (- (expt 2 64) 1) port)    ;how much to free
    (write-int 0 port)
    (write-int 0 port)
    (write-int 0 port)))

(define (text-with-reference path port)
  (write-string "strict-paths-reference" port)
  (write-string "text" port)
  (write-string-list (list path) port))

(check-paths "delete-paths" 20 (collect 3))
(check "live paths, given <store>/.." 'invalid
       (request 20 (lambda (port) ((collect 0) (in-store "..") port))))
(check-good "live paths" 20 (collect 0) real)
(check-paths "substitutable-path-info" 30 path-list)
(check-good "substitutable-path-info" 30 path-list missing read-int 'empty)
(check-paths "substitutable-paths" 32 path-list)
(check-good "substitutable-paths" 32 path-list missing read-string-list 'empty)
(check-paths "valid-paths" 31 path-list
             #:beyond 'outside #:within 'empty #:reply read-string-list)
(check-good "valid-paths" 31 path-list real read-string-list)
(check-paths "add-text-to-store, reference" 8 text-with-reference)
(check-good "add-text-to-store, reference" 8 text-with-reference real)

;;;
;;; One path.
;;;

(define (one-path path port)
  (write-string path port))

(define (path-unsigned path port)
  (write-string path port)
  (write-int 0 port))

(check-paths "valid-path?" 1 one-path
             #:beyond 'outside #:within 'empty #:reply read-int)
(check-good "valid-path?" 1 one-path real read-int)
(check-paths "has-substitutes?" 3 one-path)
(check-good "has-substitutes?" 3 one-path real read-int 'empty)
(check-paths "query-path-hash" 4 one-path)
(check-good "query-path-hash" 4 one-path real)
(check-paths "references" 5 one-path #:beyond 'outside)
(check-good "references" 5 one-path real)
(check-paths "referrers" 6 one-path
             #:beyond 'outside #:within 'empty #:reply read-string-list)
(check-good "referrers" 6 one-path real)
(check-paths "ensure-path" 10 one-path)
(check-good "ensure-path" 10 one-path real)
;; Temporary roots need not be items: helpers root their temporary files.
(check-paths "add-temp-root" 11 one-path #:beyond 'outside #:within 'accepted)
(check-good "add-temp-root" 11 one-path real)
(check-paths "export-path" 16 path-unsigned)
(check-good "export-path" 16 path-unsigned real (const #t) 'accepted
            (call-with-values open-bytevector-output-port
              (lambda (port get) port)))
(check-paths "query-deriver" 18 one-path)
(check-good "query-deriver" 18 one-path real)
(check-paths "query-derivation-outputs" 22 one-path #:beyond 'outside)
(check-good "query-derivation-outputs" 22 one-path real)
(check-paths "query-path-info" 26 one-path)
(check-good "query-path-info" 26 one-path real)
(check-paths "derivation-output-names" 28 one-path)
(check-good "derivation-output-names" 28 one-path real)
(check-paths "valid-derivers" 33 one-path
             #:beyond 'outside #:within 'empty #:reply read-string-list)
(check-good "valid-derivers" 33 one-path real)

;;;
;;; Build requests: a path, or a derivation, "!" and outputs.
;;;

(define (build thing port)
  (write-string-list (list thing) port)
  (write-int 0 port))                           ;normal mode

(check-paths "build" 9 build #:beyond 'outside)
(check-good "build" 9 build real)
(let ((drv (item-name "missing.drv")))
  (for-each
   (match-lambda
     ((thing expected)
      (check (format #f "build ~s" thing) expected
             (request 9 (lambda (port) (build thing port))))))
   `((,(string-append drv "!..") "can't begin with dot")
     (,(string-append drv "!out,.hidden") "can't begin with dot")
     (,(string-append drv "!a b") "invalid character")
     (,(string-append drv "!../etc") outside)
     (,(string-append missing "!out") "outputs requested for non-derivation")
     (,(string-append missing "!") "outputs requested for non-derivation")
     (,(string-append (in-store "..") "!out") invalid))))

;;;
;;; Imported archives: the path, its references and its deriver.
;;;

(define (write-regular-file port)
  (write-file-tree "file" port
                   #:file-type+size (lambda (_) (values 'regular 4))
                   #:file-port
                   (lambda (_) (open-bytevector-input-port
                                (string->utf8 "data")))))

;; An unsigned export of one file under the name PATH.
(define (archive path references deriver)
  (open-bytevector-input-port
   (call-with-values open-bytevector-output-port
     (lambda (port get)
       (write-int 1 port)
       (write-regular-file port)
       (write-int #x4558494e port)
       (write-string path port)
       (write-string-list references port)
       (write-string deriver port)
       (write-int 0 port)                       ;no signature
       (write-int 0 port)
       (get)))))

(define (import path references deriver)
  (request 27 (const #t) (const #t) (archive path references deriver)))

(for-each (lambda (path)
            (check (format #f "import ~s" path) 'invalid
                   (import path '() ""))
            (check (format #f "import with reference ~s" path) 'invalid
                   (import missing (list path) ""))
            (check (format #f "import with deriver ~s" path) 'invalid
                   (import missing '() path)))
          (append outside malformed))
;; Good paths come as far as the signature.
(check "unsigned import of good paths" "lacks a signature"
       (import missing (list real) (item-name "missing.drv")))

;;;
;;; Names to add under.  The connection goes on after a refusal.
;;;

(define (file-under name)
  (lambda (port)
    (write-string name port)
    (write-int 1 port)                          ;obsolete, always 1
    (write-int 0 port)                          ;not recursive
    (write-string "sha256" port)
    (write-regular-file port)))

(define (text-under name)
  (lambda (port)
    (write-string name port)
    (write-string "text" port)
    (write-string-list '() port)))

(for-each
 (lambda (operation write-arguments what)
   (for-each
    (lambda (name)
      (let ((client (connect)))
        (check (format #f "~a named ~s" what name) "name"
               (send client operation (write-arguments name) (const #t) #f))
        ;; Asked about a path that is not there, so that no answer left over
        ;; from the refused request can pass for this one.
        (check (format #f "the request after ~a named ~s" what name) 'empty
               (send client 1 (lambda (port) (write-string missing port))
                     read-int #f))
        (false-if-exception (close-connection client))))
    '("" "." ".." ".links" "a/b" "a b")))
 (list 7 8)
 (list file-under text-under)
 (list "add-to-store" "add-text-to-store"))

;;;
;;; A collection asked for by a remote client is refused, and nothing of the
;;; request is left to be taken for the next ones.  The C++ daemon ends the
;;; connection instead of serving it on.
;;;

(let ((client (open-connection (getenv "STRICT_PATHS_REMOTE"))))
  (set-build-options client #:use-substitutes? #f)
  (check "a remote collection" "disabled for remote hosts"
         (send client 20
               (lambda (port) ((collect 3) (in-store "..") port))
               (const #t) #f))
  (check "the request after a remote collection" 'answered-or-ended
         (send client 1 (lambda (port) (write-string missing port))
               read-int #f))
  (false-if-exception (close-connection client)))

;;;
;;; What a substituter reports is held to the same rules: it reports only what
;;; it was asked about, and every path it names is a store item.
;;;

;; What the substituter answers to COMMAND from now on.
(define (answer command . lines)
  (call-with-output-file
      (string-append (getenv "STRICT_PATHS_REPLIES") "/" command)
    (lambda (port)
      (for-each (lambda (line) (display line port) (newline port)) lines)
      (newline port))))

(define (info path deriver . references)
  (append (list path deriver (length references))
          references
          (list 1 1)))                          ;download and NAR sizes

;; Ask operation OP about MISSING, substitutes on.
(define (query op read-reply)
  (let ((client (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options client #:use-substitutes? #t)
    (let ((result (send client op
                        (lambda (port) (write-string-list (list missing) port))
                        read-reply #f)))
      (false-if-exception (close-connection client))
      result)))

(define unasked (item-name "unasked"))
(define bad-reports
  (list (in-store "..") (in-store ".links") "/etc/passwd"))
(define unexpected "got unexpected path")

(define (check-info what expected . lines)
  (apply answer "info" lines)
  (check (format #f "substituter info, ~a" what) expected (query 30 read-int)))

(define (check-have what expected . lines)
  (apply answer "have" lines)
  (check (format #f "substituter have, ~a" what) expected
         (query 32 read-string-list)))

(define deriver (item-name "missing.drv"))

;; Good answers, to see that the substituter is asked and understood.
(apply check-info "a good answer" 'one (info missing deriver missing real))
(check-have "a good answer" 'accepted missing)

(for-each
 (lambda (bad)
   (apply check-info (format #f "path ~s" bad) unexpected (info bad ""))
   (apply check-info (format #f "deriver ~s" bad) 'invalid (info missing bad))
   (apply check-info (format #f "reference ~s" bad) 'invalid
          (info missing "" real bad))
   (check-have (format #f "path ~s" bad) 'invalid bad))
 bad-reports)

(apply check-info "a path not asked about" unexpected (info unasked ""))
(apply check-info "a path reported twice" unexpected
       (append (info missing "") (info missing "")))
(check-have "a path not asked about" unexpected unasked)
(check-have "a path reported twice" unexpected missing missing)

(close-connection store)
(format #t "strict-paths: ~a cases, ~a failed~%" cases failures)
(when (zero? failures)
  (display "strict-paths: PASS\n"))
(exit (if (zero? failures) 0 1))
