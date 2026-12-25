;; Regression: the substitution of a derivation's output realises the
;; output's missing references first, each the same way, and the derivation is
;; built only when that fails (see substitute-closure.sh).
;;
;; Usage:
;;   substitute-closure.scm serve DIRECTORY PORT-FILE
;;     Serve the files of DIRECTORY over HTTP on a free port of 127.0.0.1,
;;     written to PORT-FILE, and log each request to the standard output.
;;   substitute-closure.scm run DIRECTORY URL KEYS TAG CASE
;;     Run CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one,
;;     with the substitutes that it writes to DIRECTORY, served at URL, and
;;     signs with the key pair in the directory KEYS; TAG names this run's
;;     store items.  CASE is one of a, b, c, d, f, or one of them after "e/"
;;     for the same with build-separate-download-slots.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (guix base32) (guix base64) (guix pki)
             ((guix serialization) #:select (write-file))
             (gcrypt hash) (gcrypt pk-crypto)
             (gnu packages bootstrap)
             (web server) (web request) (web response) (web uri)
             (rnrs bytevectors) (rnrs io ports)
             (ice-9 match) (ice-9 regex)
             (srfi srfi-1) (srfi srfi-9) (srfi srfi-26) (srfi srfi-34))

(define (serve directory port-file)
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
              (file (string-append directory path)))
         (format #t "~a ~a~%" (request-method request) path)
         (force-output)
         (if (and (not (string-contains path ".."))
                  (file-exists? file)
                  (not (file-is-directory? file)))
             (values (build-response
                      #:headers '((content-type application/octet-stream)))
                     (call-with-input-file file get-bytevector-all
                       #:binary #t))
             (values (build-response #:code 404) ""))))
     'http (list #:socket sock))))

;; The cases.  Each item is (LABEL INPUTS REFERENCES SUBSTITUTE): the
;; derivation of label LABEL has the derivations of INPUTS as inputs and its
;; built output names the outputs of REFERENCES.  SUBSTITUTE is #f when the
;; output has no substitute, or else the labels of the substitute's
;; references, which may include LABEL itself.  X is a build-time input that
;; no output refers to.  PREBUILT items are built before the request for A,
;; with substitutes off.  The expectations are what the C++ daemon does.
(define-record-type <case>
  (make-case items prebuilt substituted built)
  case?
  (items case-items)
  (prebuilt case-prebuilt)
  (substituted case-substituted)
  (built case-built))

(define %cases
  `(;; A and its reference B are substitutable and absent: both are
    ;; substituted, B first; nothing is built, X is not realised.
    ("a" . ,(make-case '(("X" () () #f)
                         ("B" () () ())
                         ("A" ("X" "B") ("B") ("B")))
                       '() '("A" "B") '()))
    ;; A chain of three: C, then B, then A.
    ("b" . ,(make-case '(("X" () () #f)
                         ("C" () () ())
                         ("B" ("C") ("C") ("C"))
                         ("A" ("X" "B") ("B") ("B")))
                       '() '("A" "B" "C") '()))
    ;; B has no substitute: the closure of A's substitute is incomplete.  The
    ;; inputs of A are built and A is substituted after them
    ;; (DerivationGoal::outputsSubstituted, retrySubstitution).
    ("c" . ,(make-case '(("X" () () #f)
                         ("B" () () #f)
                         ("A" ("X" "B") ("B") ("B")))
                       '() '("A") '("B" "X")))
    ;; B is valid already: A alone is substituted.
    ("d" . ,(make-case '(("X" () () #f)
                         ("B" () () #f)
                         ("A" ("X" "B") ("B") ("B")))
                       '("B") '("A") '()))
    ;; A's substitute refers to A itself and to B.
    ("f" . ,(make-case '(("X" () () #f)
                         ("B" () () ())
                         ("A" ("X" "B") ("B") ("A" "B")))
                       '() '("A" "B") '()))))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define raw-set-options
  (hashq-ref (module-ref (resolve-module '(guix store)) '%client-stubs)
             'set-options))

(define (configure store url separate?)
  (if separate?
      (raw-set-options store #:keep-failed? #f #:keep-going? #f
                       #:fallback? #f #:verbosity 0 #:offload? #f
                       #:build-verbosity 0 #:log-type 0
                       #:print-build-trace #t #:use-substitutes? #t
                       #:settings
                       `(("substitute-urls" . ,url)
                         ("build-separate-download-slots" . "true")
                         ("build-max-download-jobs" . "1")))
      (set-build-options store #:use-substitutes? #t #:offload? #f
                         #:fallback? #f #:print-build-trace #t
                         #:substitute-urls (list url))))

(define (read-key file)
  (call-with-input-file file (compose string->canonical-sexp get-string-all)))

(define (run directory url keys tag name)
  (define separate? (string-prefix? "e/" name))
  (define ensure? (string-prefix? "ensure/" name))
  (when (and ensure? (not (member name '("ensure/b" "ensure/c"))))
    (error "no such ensure-path case" name))
  (define base-name
    (cond (separate? (string-drop name 2))
          (ensure? (string-drop name 7))
          (else name)))
  (define the-case
    (or (assoc-ref %cases base-name)
        (error "no such case" name)))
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

  (define store (store-connection))
  (configure store url separate?)
  (%graft? #f)

  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define builder
    (add-text-to-store store "substitute-closure-builder.sh"
                       "printf '%s %s\\n' \"$label\" \"$refs\" > \"$out\"\n"))

  ;; The derivations, by label.
  (define derivations
    (fold (lambda (item table)
            (match item
              ((label inputs references _)
               (let ((inputs (map (cut assoc-ref table <>) inputs))
                     (references (map (lambda (label)
                                        (derivation->output-path
                                         (assoc-ref table label)))
                                      references)))
                 (acons label
                        (derivation store
                                    (string-append "substitute-closure-" tag
                                                   "-" (string-map
                                                        (lambda (c)
                                                          (if (char=? c #\/) #\- c))
                                                        name)
                                                   "-" label)
                                    shell (list "-e" builder)
                                    #:sources (list shell builder)
                                    #:inputs (map derivation-input inputs)
                                    #:env-vars
                                    `(("label" . ,label)
                                      ("refs" . ,(string-join references))))
                        table)))))
          '()
          (case-items the-case)))
  (define (output label)
    (derivation->output-path (assoc-ref derivations label)))

  ;; A NAR of a regular file and a signed narinfo for each substitute, as
  ;; `guix publish' writes them.
  (define (publish label references)
    (let* ((item (output label))
           (hash-part (store-path-hash-part item))
           (file (string-append directory "/" hash-part ".out"))
           (nar (string-append directory "/" hash-part ".nar")))
      (call-with-output-file file
        (lambda (port)
          (format port "~a substitute ~a~%" label
                  (string-join (map output references)))))
      (call-with-output-file nar
        (lambda (port)
          (write-file file port)))
      (let ((info (format #f "StorePath: ~a
NarHash: sha256:~a
NarSize: ~a
References: ~a
Deriver: ~a~%"
                          item
                          (bytevector->nix-base32-string
                           (call-with-input-file nar port-sha256))
                          (stat:size (stat nar))
                          (string-join (map (compose basename output)
                                            references))
                          (basename (derivation-file-name
                                     (assoc-ref derivations label))))))
        (call-with-output-file (string-append directory "/" hash-part
                                              ".narinfo")
          (lambda (port)
            (format port "~aSignature: 1;localhost;~a~%URL: ~a.nar~%Compression: none~%"
                    info (signature info) hash-part))))))

  (call-with-output-file (string-append directory "/nix-cache-info")
    (lambda (port)
      (format port "StoreDir: ~a~%WantMassQuery: 0~%Priority: 10~%"
              (%store-prefix))))
  (for-each (match-lambda
              ((label _ _ #f) #t)
              ((label _ _ references) (publish label references)))
            (case-items the-case))

  ;; On a connection of their own: once a connection has turned substitutes
  ;; off, both daemons ignore turning them on again.
  (unless (null? (case-prebuilt the-case))
    (let ((other (store-connection)))
      (set-build-options other #:use-substitutes? #f #:offload? #f)
      (build-derivations other (map (cut assoc-ref derivations <>)
                                    (case-prebuilt the-case)))
      (close-connection other)))

  ;; Ensure-path uses opcode 10 directly. It must realise the same reference
  ;; closure as a derivation output's substitution goal, without building the
  ;; derivations that were used only to construct this fixture's store paths.
  (define request-name (if ensure? "ensure-path" "build"))
  (define failure #f)
  (define trace
    (call-with-output-string
      (lambda (port)
        (parameterize ((current-build-output-port port))
          (guard (c ((store-protocol-error? c)
                     (set! failure (store-protocol-error-message c))))
            (if ensure?
                (ensure-path store (output "A"))
                (build-derivations store (list (assoc-ref derivations "A")))))))))
  (define (substitution-sequence event key)
    (filter-map (lambda (m)
                  (let ((path (match:substring m 1)))
                    (any (match-lambda
                           ((label . drv)
                            (and (string=? path (key drv)) label)))
                         derivations)))
                (list-matches (string-append "@ " event " ([^ \n]+)") trace)))
  (define (labels event key)
    (sort (substitution-sequence event key) string<?))
  (define substituted (labels "substituter-succeeded" derivation->output-path))
  (define substituted-order
    (substitution-sequence "substituter-succeeded" derivation->output-path))
  (define built (labels "build-started" derivation-file-name))
  (define (show labels)
    (if (null? labels) "-" (string-join labels)))
  (define valid
    (sort (filter (compose (cut valid-path? store <>) output)
                  (map car derivations))
          string<?))
  (format #t "~a: substituted ~a; order ~a; built ~a; valid ~a~%"
          name (show substituted) (show substituted-order) (show built) (show valid))
  (when failure
    (format #t "~a: ~a failed: ~a~%" name request-name failure))
  (let* ((ensure-chain? (string=? name "ensure/b"))
         (ensure-missing? (string=? name "ensure/c"))
         (expected-substituted
          (cond (ensure-chain? (case-substituted the-case))
                (ensure? '())
                (else (case-substituted the-case))))
         (expected-built (if ensure? '() (case-built the-case)))
         (expected-valid
          (sort (delete-duplicates
                 (append (case-prebuilt the-case) expected-substituted expected-built))
                string<?))
         (ok (and (if ensure-chain? (not failure)
                      (if ensure-missing? failure (not failure)))
                  (equal? substituted expected-substituted)
                  (equal? built expected-built)
                  (equal? valid expected-valid)
                  (or (not ensure-chain?)
                      (equal? substituted-order '("C" "B" "A")))
                  (or (not ensure-missing?)
                      (not (valid-path? store (output "A")))))))
    (unless ok
      (display trace))
    (format #t "~a: ~a~%" name (if ok "pass" "FAIL"))
    (close-connection store)
    (exit (if ok 0 1))))

(match (command-line)
  ((_ "serve" directory port-file)
   (serve directory port-file))
  ((_ "run" directory url keys tag name)
   (run directory url keys tag name)))
