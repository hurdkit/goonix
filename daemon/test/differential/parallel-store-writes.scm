;; Regression: parallel builds leave the store directory as they found it,
;; and a build cancelled while it registers its outputs leaves no output
;; registered that is not on disk (see parallel-store-writes.sh).
;;
;; Usage:
;;   parallel-store-writes.scm serve DIRECTORY PORT-FILE
;;     Serve the files of DIRECTORY over HTTP on a free port of 127.0.0.1,
;;     written to PORT-FILE.
;;   parallel-store-writes.scm run DIRECTORY URL TAG CASE
;;     Run CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one,
;;     with payloads that it writes to DIRECTORY, served at URL; TAG names the
;;     store items.  CASE is parallel or cancel.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix monads) (guix download)
             (guix tests) (gnu packages bootstrap)
             (gcrypt hash)
             (web server) (web request) (web response) (web uri)
             (rnrs bytevectors) (rnrs io ports)
             (ice-9 match) (ice-9 threads)
             (srfi srfi-1) (srfi srfi-26) (srfi srfi-34))

(define (serve directory port-file)
  (let ((sock (socket PF_INET SOCK_STREAM 0)))
    (setsockopt sock SOL_SOCKET SO_REUSEADDR 1)
    (bind sock AF_INET INADDR_LOOPBACK 0)
    (listen sock 128)
    (call-with-output-file (string-append port-file ".new")
      (lambda (port)
        (format port "~a~%" (sockaddr:port (getsockname sock)))))
    (rename-file (string-append port-file ".new") port-file)
    (run-server
     (lambda (request body)
       (let* ((path (uri-path (request-uri request)))
              (file (string-append directory path)))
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

(define url-fetch* (store-lower url-fetch))

(define (run directory url tag name)
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define (connect)
    (let ((store (store-connection)))
      (set-build-options store #:use-substitutes? #f #:offload? #f
                         #:keep-going? #t #:max-build-jobs 3)
      store))
  (define store (connect))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define (store-mode)
    (stat:perms (stat (%store-prefix))))
  ;; Big enough for the deduplication of the store (8 KiB and more).
  (define (payload n)
    (string-append (format #f "payload ~a ~a~%" tag n)
                   (make-string 9000 #\x) "\n"))

  (match name
    ;; Many fixed-output downloads and plain builds at once, each writing a
    ;; file of its own to the store, the downloads and the builds in turn in
    ;; the request.  A build's output is big enough that the daemon takes a
    ;; while over it, while downloads go on.
    ("parallel"
     (let ()
       (define mode-before (store-mode))
       (define downloads
         (map (lambda (n)
                (let ((file (format #f "~a/payload-~a-~a" directory tag n)))
                  (call-with-output-file file
                    (lambda (port) (display (payload n) port)))
                  (url-fetch* store (format #f "~a/payload-~a-~a" url tag n)
                              'sha256 (sha256 (string->utf8 (payload n)))
                              (format #f "parallel-store-writes-~a-download-~a"
                                      tag n)
                              #:guile %bootstrap-guile)))
              (iota 48)))
       (define builder
         (add-text-to-store store "parallel-store-writes-builder.sh"
                            "s=xxxxxxxx; i=0; while test $i -lt 19; do s=$s$s; i=$((i + 1)); done; printf '%s %s\\n' \"$n\" \"$s\" > \"$out\"\n"))
       (define builds
         (map (lambda (n)
                (derivation store (format #f "parallel-store-writes-~a-build-~a" tag n)
                            shell (list "-e" builder)
                            #:sources (list shell builder)
                            #:env-vars `(("n" . ,(number->string n)))))
              (iota 48)))
       (define all (append-map list downloads builds))
       ;; The modes the store directory has while the builds run.
       (define seen (list mode-before))
       (define building #t)
       (define monitor
         (begin-thread
          (let loop ()
            (when building
              (let ((mode (store-mode)))
                (unless (memv mode seen) (set! seen (cons mode seen))))
              (usleep 200)
              (loop)))))
       (define result
         (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
           (build-derivations store all)
           #t))
       (set! building #f)
       (join-thread monitor)
       (format #t "  the request: ~a~%" result)
       (define outputs (map derivation->output-path all))
       (define built (filter (cut valid-path? store <>) outputs))
       (format #t "  outputs valid: ~a of ~a~%" (length built) (length outputs))
       (format #t "  store directory mode: ~o before, ~o after, ~{~o~^ ~} while building~%"
               mode-before (store-mode) (reverse seen))
       (expect "every build succeeds" (eq? result #t))
       (expect "every output is valid" (= (length built) (length outputs)))
       (expect "every valid output is on disk" (every file-exists? built))
       (expect "the store directory keeps its mode while building" (equal? seen (list mode-before)))
       (expect "the store directory keeps its mode" (= mode-before (store-mode)))))

    ;; A build of many outputs cancelled once the first of them is valid.
    ("cancel"
     (let ()
       (define builder
         (add-text-to-store store "parallel-store-writes-outputs.sh"
                            "for o in $names; do eval \"p=\\$$o\"; printf '%s %s\\n' \"$o\" \"$n\" > \"$p\"; done\n"))
       (define names (map (lambda (i) (format #f "o~a" i)) (iota 200)))
       (define (attempt k)
         (let* ((drv (derivation store (format #f "parallel-store-writes-~a-cancel-~a" tag k)
                                 shell (list "-e" builder)
                                 #:outputs names
                                 #:sources (list shell builder)
                                 #:env-vars `(("n" . ,(number->string k))
                                              ("names" . ,(string-join names)))))
                (paths (map (cut derivation->output-path drv <>) names))
                (other (connect))
                (thread (begin-thread
                         (guard (c (#t 'cancelled))
                           (build-derivations other (list drv))
                           'built))))
           ;; Cancel the request as soon as an output is registered.
           (let loop ((n 0))
             (cond ((any (cut valid-path? store <>) paths)
                    (shutdown (store-connection-socket other) 2))
                   ((> n 3000) (shutdown (store-connection-socket other) 2))
                   (else (usleep 2000) (loop (+ n 1)))))
           (let ((result (join-thread thread (+ (current-time) 60) 'timeout)))
             ;; The daemon finishes with the request before the next one.
             (usleep 2000000)
             (let* ((valid (filter (cut valid-path? store <>) paths))
                    (missing (remove file-exists? valid)))
               (format #t "  attempt ~a: ~a; ~a of ~a outputs valid, ~a of them missing~%"
                       k result (length valid) (length paths) (length missing))
               (null? missing)))))
       (define results (map attempt (iota 5)))
       (expect "every output that is valid is on disk" (every identity results)))))

  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (close-connection store)
  (exit (null? failures)))

(match (command-line)
  ((_ "serve" directory port-file)
   (serve directory port-file))
  ((_ "run" directory url tag name)
   (run directory url tag name)))
