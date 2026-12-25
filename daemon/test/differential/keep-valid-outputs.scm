;; Regression: a build of a derivation leaves its outputs that are valid
;; already alone (see keep-valid-outputs.sh).
;;
;; Usage: keep-valid-outputs.scm GATE CASE
;; Runs CASE against the daemon of GUIX_DAEMON_SOCKET, or the default one.
;; GATE is a directory that builders can write to, also inside a chroot
;; (the client adds it to build-extra-chroot-dirs), holding the FIFO `tick'.
;; The derivation of each case has the outputs out and lib.  Its builder
;; counts its runs in GATE, writes the count to lib and the count and lib's
;; file name to out; it waits for a file of the test from its second run on
;; when WAIT is set, and fails from its second run on when FAIL is set.  With
;; DETERMINISTIC the count is 0 and out does not name lib.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (rnrs io ports) (ice-9 match) (ice-9 threads)
             (srfi srfi-34))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define raw-set-options
  (hashq-ref (module-ref (resolve-module '(guix store)) '%client-stubs)
             'set-options))

(define (configure store gate)
  ;; No substitutes: the outputs are made by builds.  GATE in the chroot.
  (raw-set-options store #:keep-failed? #f #:keep-going? #f
                   #:fallback? #f #:verbosity 0 #:offload? #f
                   #:build-verbosity 0 #:log-type 0
                   #:print-build-trace #t #:use-substitutes? #f
                   #:settings `(("build-extra-chroot-dirs" . ,gate))))

(define (connect gate)
  (let ((store (store-connection)))
    (configure store gate)
    store))

(define (contents file)
  (and (file-exists? file)
       (call-with-input-file file get-string-all)))

(define (wait-for file)
  (let loop ((n 0))
    (unless (file-exists? file)
      (when (> n 6000) (error "no such file" file))
      (usleep 20000)
      (loop (+ n 1)))))

(define (run gate name)
  (define store (connect gate))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define builder
    (add-text-to-store store "keep-valid-outputs-builder.sh" "\
# The gate's files are shared by the build users of successive builds.
umask 000
n=0
if test -e \"$gate/count-$case\"; then read n < \"$gate/count-$case\"; fi
n=$((n + 1))
printf '%s\\n' \"$n\" > \"$gate/count-$case\"
if test -n \"$deterministic\"; then n=0; fi
if test -n \"$wait\" && test \"$n\" -ge 2; then
  printf started > \"$gate/started-$case\"
  i=0
  while ! test -e \"$gate/release-$case\"; do
    i=$((i + 1))
    test \"$i\" -lt 600 || exit 1
    read -t 1 _ <> \"$gate/tick\" || true
  done
fi
# Outputs that others can write to are refused (C++ registerOutputs).
umask 022
printf 'lib %s\\n' \"$n\" > \"$lib\"
if test -n \"$deterministic\"; then
  printf 'out %s\\n' \"$n\" > \"$out\"
else
  printf 'out %s %s\\n' \"$n\" \"$lib\" > \"$out\"
fi
if test -n \"$fail\" && test \"$n\" -ge 2; then exit 1; fi
"))
  (define (make-drv . env)
    (derivation store (string-append "keep-valid-outputs-" name)
                shell (list "-e" builder)
                #:outputs '("out" "lib")
                #:sources (list shell builder)
                #:env-vars `(("gate" . ,gate) ("case" . ,name) ,@env)))
  (define drv
    (match name
      ("a" (make-drv))
      ("b" (make-drv '("fail" . "1")))
      ((or "c" "d") (make-drv '("wait" . "1")))
      ((or "e-check" "e-repair") (make-drv '("deterministic" . "1")))
      ("e-check-differs" (make-drv))))
  (define out (derivation->output-path drv "out"))
  (define lib (derivation->output-path drv "lib"))
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define (info path)
    (let ((info (query-path-info store path)))
      (list (path-info-hash info) (path-info-nar-size info)
            (path-info-registration-time info)
            (path-info-references info))))
  ;; Build DRV in MODE on a connection of its own: #t, or the error message.
  (define* (build #:optional (mode (build-mode normal)))
    (let ((other (connect gate)))
      (guard (c ((store-protocol-error? c)
                 (close-connection other)
                 (store-protocol-error-message c)))
        (build-derivations other (list drv) mode)
        (close-connection other)
        #t)))

  ;; Both outputs built; then, except for check and repair, out deleted, so
  ;; that lib is valid and out is not.
  (unless (eq? (build) #t) (error "the first build failed"))
  (unless (member name '("e-check" "e-check-differs" "e-repair"))
    (let ((other (connect gate)))
      (delete-paths other (list out))
      (close-connection other))
    (when (valid-path? store out) (error "out is still valid")))
  (define lib-before (contents lib))
  (define lib-info-before (info lib))
  (define out-before (contents out))
  (define (lib-unchanged)
    (expect "lib is valid" (valid-path? store lib))
    (expect "lib is on disk with its contents" (equal? (contents lib) lib-before))
    (expect "lib's registration is unchanged"
            (and (valid-path? store lib) (equal? (info lib) lib-info-before))))
  (define (out-built)
    (expect "out is valid" (valid-path? store out))
    (expect "out names lib" (and (contents out)
                                 (string-contains (contents out) lib)))
    (expect "out refers to lib"
            (and (valid-path? store out)
                 (member lib (references store out)))))
  (match name
    ;; The build succeeds.
    ("a"
     (expect "the build succeeds" (eq? (build) #t))
     (lib-unchanged)
     (out-built))
    ;; The builder fails.
    ("b"
     (expect "the build fails" (string? (build)))
     (lib-unchanged)
     (expect "out is not valid" (not (valid-path? store out))))
    ;; While the builder runs, lib is there; then the client goes away (c),
    ;; or the builder goes on (d).
    ((or "c" "d")
     (let* ((other (connect gate))
            (result #f)
            (thread (begin-thread
                     (set! result
                       (guard (c (#t 'disconnected))
                         (build-derivations other (list drv))
                         #t)))))
       (wait-for (string-append gate "/started-" name))
       (format #t "  the builder runs~%")
       (lib-unchanged)
       (if (string=? name "c")
           (begin
             (shutdown (store-connection-socket other) 2)
             (join-thread thread)
             (format #t "  the client went away: ~a~%" result)
             ;; Built again to the end; it waits for the output locks of the
             ;; build that was cancelled.
             (call-with-output-file (string-append gate "/release-" name)
               (const #t))
             (expect "the build after the cancelled one succeeds"
                     (eq? (build) #t)))
           (begin
             (call-with-output-file (string-append gate "/release-" name)
               (const #t))
             (join-thread thread)
             (expect "the build succeeds" (eq? result #t))))
       (lib-unchanged)
       (out-built)))
    ;; A check of a deterministic derivation passes and changes nothing.
    ("e-check"
     (expect "the check passes" (eq? (build (build-mode check)) #t))
     (lib-unchanged)
     (expect "out is unchanged" (equal? (contents out) out-before)))
    ;; A check of a derivation that is not deterministic fails and changes
    ;; nothing.  C++ registerOutputs throws a plain Error at the first output
    ;; that differs, here lib: the request ends with it and status 1, not as
    ;; a failed build.
    ("e-check-differs"
     (let* ((other (connect gate))
            (result (guard (c ((store-protocol-error? c)
                               (list (store-protocol-error-status c)
                                     (store-protocol-error-message c))))
                      (build-derivations other (list drv) (build-mode check))
                      #t)))
       (close-connection other)
       (format #t "  check: ~a~%" result)
       (expect "the check fails as not deterministic"
               (equal? result
                       (list 1 (format #f "derivation `~a' may not be \
deterministic: output `~a' differs"
                                       (derivation-file-name drv) lib))))
       (lib-unchanged)
       (expect "out is unchanged" (equal? (contents out) out-before))))
    ;; A repair of a damaged output puts it right.
    ("e-repair"
     (chmod out #o644)
     (call-with-output-file out (lambda (port) (display "damaged\n" port)))
     (expect "the repair succeeds" (eq? (build (build-mode repair)) #t))
     (expect "out is put right" (equal? (contents out) out-before))
     (expect "lib is valid" (valid-path? store lib))
     (expect "lib has its contents" (equal? (contents lib) lib-before))))
  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (close-connection store)
  (exit (null? failures)))

(match (command-line)
  ((_ gate name) (run gate name)))
