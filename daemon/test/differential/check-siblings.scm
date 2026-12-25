;; Regression: a check build (--check) of a derivation whose outputs refer to
;; one another compares each output with its sibling's paths as they were,
;; and finds a deterministic build deterministic (see check-siblings.sh).
;;
;; Usage: check-siblings.scm TAG CASE
;;   Run CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one;
;;   TAG names the store items.  CASE is siblings or control.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (rnrs io ports)
             (ice-9 match)
             (srfi srfi-1) (srfi srfi-34))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define (run tag name)
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define store (store-connection))
  (set-build-options store #:use-substitutes? #f #:offload? #f)
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define (make label text)
    (let ((builder (add-text-to-store store
                                      (string-append "check-siblings-" label
                                                     ".sh")
                                      text)))
      (derivation store (string-append "check-siblings-" tag "-" label)
                  shell (list "-e" builder)
                  #:outputs '("out" "lib" "doc")
                  #:sources (list shell builder))))
  ;; Build DRV in MODE; return #t or the daemon's error message.
  (define (build drv mode)
    (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
      (build-things store (list (derivation-file-name drv)) mode)
      #t))
  (define (contents drv output)
    (call-with-input-file (derivation->output-path drv output) get-string-all))

  (match name
    ;; out names lib and itself, doc names out: the same bytes each time.
    ("siblings"
     (let* ((drv (make "siblings"
                       (string-append
                        "printf 'library\\n' > \"$lib\"\n"
                        "printf 'uses %s and %s\\n' \"$lib\" \"$out\" > \"$out\"\n"
                        "printf 'documents %s\\n' \"$out\" > \"$doc\"\n")))
            (built (build drv (build-mode normal)))
            (before (map (lambda (output) (contents drv output))
                         '("out" "lib" "doc")))
            (checked (build drv (build-mode check))))
       (format #t "  normal build: ~a~%  check build: ~a~%" built checked)
       (expect "the build succeeds" (eq? built #t))
       (expect "out names lib"
               (string-contains (first before)
                                (derivation->output-path drv "lib")))
       (expect "the check finds it deterministic" (eq? checked #t))
       (expect "the outputs are as they were"
               (equal? before (map (lambda (output) (contents drv output))
                                   '("out" "lib" "doc"))))))

    ;; out differs each time: the check must say so.
    ("control"
     (let* ((drv (make "control"
                       (string-append
                        "printf 'library\\n' > \"$lib\"\n"
                        "printf 'run %s %s\\n' \"$RANDOM\" \"$RANDOM\" > \"$out\"\n"
                        "printf 'doc\\n' > \"$doc\"\n")))
            (built (build drv (build-mode normal)))
            (checked
             (guard (c ((store-protocol-error? c)
                        (list (store-protocol-error-status c)
                              (store-protocol-error-message c))))
               (build-things store (list (derivation-file-name drv))
                             (build-mode check))
               #t)))
       (format #t "  normal build: ~a~%  check build: ~a~%" built checked)
       (expect "the build succeeds" (eq? built #t))
       ;; C++ registerOutputs throws this as a plain Error, not as a failed
       ;; build: the request ends with it and status 1.
       (expect "the check finds it not deterministic"
               (equal? checked
                       (list 1 (format #f "derivation `~a' may not be \
deterministic: output `~a' differs"
                                       (derivation-file-name drv)
                                       (derivation->output-path drv "out"))))))))

  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (close-connection store)
  (exit (null? failures)))

(match (command-line)
  ((_ tag name)
   (run tag name)))
