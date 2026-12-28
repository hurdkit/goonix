;; The client side of build-log-close.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-34))

(define step (cadr (command-line)))
(define signal (getenv "LOG_SIGNAL"))
(%graft? #f)

(define (connect)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:use-substitutes? #f #:offload? #f
                       #:max-build-jobs 4)
    store))

(define (drv store name body)
  (let* ((shell (add-to-store store "bash" #t "sha256"
                              (search-bootstrap-binary "bash" (%current-system))))
         (script (add-text-to-store store (string-append name ".sh") body)))
    (derivation store name shell (list "-e" script)
                #:sources (list shell script))))

(define (touch file)
  (call-with-output-file file (const #t)))

;; With builtins only: the builder has no other program.
(define (until file)
  (string-append "while ! test -e " signal "/" file "; do\n"
                 "  read -t 0.05 _ <> " signal "/tick || true\n"
                 "done\n"))

(cond
 ((string=? step "gone")
  (let ((store (connect)))
    (build-derivations
     store
     (list (drv store "gone"
                (string-append
                 ;; Job control gives the job a process group of its own.
                 "set -m\n"
                 ;; Lines long enough to fill the pipe in a moment if nobody
                 ;; reads it.
                 "line=$(printf %4096s)\n"
                 "echo $$ > " signal "/gone.pid\n"
                 ;; Before the writer starts: its lines do not go out in one
                 ;; write, and this one could fall inside one of them.
                 "echo first line of gone\n"
                 "( while ! test -e " signal "/release; do\n"
                 "    echo \"$line\" || break\n"
                 "    if test -e " signal "/count; then echo . >> " signal "/written; fi\n"
                 "    read -t 0.05 _ <> " signal "/tick || true\n"
                 "  done ) &\n"
                 "echo $! > " signal "/writer.pid\n"
                 "set +m\n"
                 (until "release")
                 "echo done > $out\n"))))))
 ((string=? step "sibling")
  (let* ((store (connect))
         (stopped (drv store "stopped"
                       (string-append "echo first line of stopped\n"
                                      ": > " signal "/stopped-wrote\n"
                                      (until "release")
                                      "echo done > $out\n")))
         (fails (drv store "fails"
                     (string-append (until "stopped-wrote")
                                    "read -t 1 _ <> " signal "/tick || true\n"
                                    "exit 1\n"))))
    (guard (c ((store-protocol-error? c) (touch (string-append signal "/failed"))))
      (build-derivations store (list stopped fails)))
    ;; The connection stays while the test looks.
    (let wait ()
      (unless (file-exists? (string-append signal "/release"))
        (usleep 50000)
        (wait)))))
 ((string=? step "others")
  ;; Clients which connect after the first one has gone receive nothing but the
  ;; replies to what they ask.
  (let* ((unasked (open-output-string))
         (none (string-append (%store-prefix) "/" (make-string 32 #\0) "-none")))
    (parameterize ((current-build-output-port unasked))
      (let ((stores (map (lambda (n) (connect)) (iota 8))))
        (do ((i 0 (+ i 1))) ((= i 10))
          (usleep 100000)
          (for-each (lambda (store) (valid-path? store none)) stores))))
    (exit (string-null? (get-output-string unasked)))))
 ((string=? step "after")
  (let ((store (connect)))
    (build-derivations
     store (list (drv store "after"
                      "echo first line of after\necho done > $out\n"))))))
