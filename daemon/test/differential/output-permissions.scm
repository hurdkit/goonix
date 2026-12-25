;; Regression: a build output that is writable by its group or by others, or
;; that the build user does not own, is rejected, as C++ registerOutputs
;; rejects it (see output-permissions.sh).
;;
;; Usage: output-permissions.scm TAG CASE SHARED
;;   Run CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one;
;;   TAG names the store items.  CASE is mode or owner.  SHARED is a
;;   directory that the builders of the owner case can all write to.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 match) (ice-9 threads)
             (srfi srfi-1) (srfi srfi-26) (srfi srfi-34))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define (run tag name shared)
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define (connect)
    (let ((store (store-connection)))
      (set-build-options store #:use-substitutes? #f #:offload? #f
                         #:keep-going? #t #:max-build-jobs 2)
      store))
  (define store (connect))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define mkdir
    (add-to-store store "mkdir" #t "sha256"
                  (search-bootstrap-binary "mkdir" (%current-system))))
  (define (script name text)
    (add-text-to-store store (string-append "output-permissions-" name ".sh")
                       text))
  (define (make name text . env)
    (let ((builder (script name text)))
      (derivation store (string-append "output-permissions-" tag "-" name)
                  shell (list "-e" builder)
                  #:sources (list shell mkdir builder)
                  #:env-vars (cons* `("mkdir" . ,mkdir) env))))
  ;; Build DRVS on a connection of their own; return what the daemon told the
  ;; client and #t or the error message.
  (define (build drvs)
    (let* ((other (connect))
           (result #f)
           (messages
            (call-with-output-string
              (lambda (port)
                (parameterize ((current-build-output-port port))
                  (set! result
                    (guard (c ((store-protocol-error? c)
                               (store-protocol-error-message c)))
                      (build-derivations other drvs)
                      #t)))))))
      (close-connection other)
      (values result messages)))
  (define (rejected? messages path)
    (string-contains messages
                     (string-append "suspicious ownership or permission on `"
                                    path "'; rejecting this build output")))

  (match name
    ;; Outputs with modes that someone other than the build user could have
    ;; changed: the build fails and the output is not valid.  One with an
    ;; ordinary mode is the control.
    ("mode"
     (let ()
       (define cases
         `(("plain" "printf plain > \"$out\"\n" #f)
           ("group-file" "umask 002; printf group > \"$out\"\n" #t)
           ("other-file" "umask 000; printf other > \"$out\"\n" #t)
           ("group-directory" "umask 002; \"$mkdir\" \"$out\"\n" #t)))
       (for-each
        (match-lambda
          ((label text suspicious?)
           (let* ((drv (make label text))
                  (path (derivation->output-path drv)))
             (call-with-values (lambda () (build (list drv)))
               (lambda (result messages)
                 (format #t "  ~a: ~a~%" label
                         (if (eq? result #t) "built" result))
                 (if suspicious?
                     (begin
                       (expect (string-append label ": the build fails")
                               (not (eq? result #t)))
                       (expect (string-append label ": the output is not valid")
                               (not (valid-path? store path)))
                       (expect (string-append label ": the client is told why")
                               (rejected? messages path)))
                     (expect (string-append label ": the output is valid")
                             (and (eq? result #t) (valid-path? store path)))))))))
        cases)))

    ;; Two builds at once without a chroot: the first puts the output of the
    ;; second in place, as its own build user, while the second runs.  The
    ;; second build's output is not its build user's: it is rejected.
    ("owner"
     (let ()
       (define victim
         (make "victim"
               (string-append
                "printf started > \"$shared/victim-started\"\n"
                "i=0\n"
                "while ! test -e \"$out\"; do\n"
                "  i=$((i + 1)); test $i -lt 20000000 || exit 1\n"
                "done\n")
               `("shared" . ,shared)))
       (define victim-path (derivation->output-path victim))
       (define intruder
         (make "intruder"
               (string-append
                "i=0\n"
                "while ! test -e \"$shared/victim-started\"; do\n"
                "  i=$((i + 1)); test $i -lt 20000000 || exit 1\n"
                "done\n"
                "printf intruder > \"$victim\"\n"
                "printf done > \"$out\"\n")
               `("shared" . ,shared)
               `("victim" . ,victim-path)))
       (call-with-values (lambda () (build (list victim intruder)))
         (lambda (result messages)
           (format #t "  the request: ~a~%" result)
           (expect "the intruder's build succeeds"
                   (valid-path? store (derivation->output-path intruder)))
           (expect "the victim's build fails"
                   (not (valid-path? store victim-path)))
           (expect "the client is told why" (rejected? messages victim-path)))))))

  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (close-connection store)
  (exit (null? failures)))

(match (command-line)
  ((_ tag name shared)
   (run tag name shared)))
