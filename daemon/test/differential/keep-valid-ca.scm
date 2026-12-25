;; Probe and regression: a build of a content-addressed derivation leaves an
;; output that is valid already alone (see keep-valid-ca.sh).
;;
;; Usage: keep-valid-ca.scm GATE CASE
;; CASE is ADDRESSING-WHAT: ADDRESSING is resolved or content; WHAT is
;; collected (out is collected, then the derivation is built again),
;; failed (the same, and the second build fails) or direct (out is
;; collected, then the resolved derivation that the first build wrote is
;; built by its own file name).
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (rnrs io ports) (ice-9 match) (ice-9 regex)
             (srfi srfi-1) (srfi srfi-26) (srfi srfi-34))

(define (store-connection)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define raw-set-options
  (hashq-ref (module-ref (resolve-module '(guix store)) '%client-stubs)
             'set-options))

(define (connect gate)
  (let ((store (store-connection)))
    (raw-set-options store #:keep-failed? #f #:keep-going? #f
                     #:fallback? #f #:verbosity 0 #:offload? #f
                     #:build-verbosity 0 #:log-type 0
                     #:print-build-trace #t #:use-substitutes? #f
                     #:settings `(("build-extra-chroot-dirs" . ,gate)))
    store))

(define (contents file)
  (and (file-exists? file)
       (call-with-input-file file get-string-all)))

(define (run gate name)
  (define addressing
    (match (string-split name #\-)
      (("resolved" _) 'resolved)
      (("content" _) 'content)))
  (define fail? (string-suffix? "-failed" name))
  (define direct? (string-suffix? "-direct" name))
  (define store (connect gate))
  (%graft? #f)
  (define shell
    (add-to-store store "bash" #t "sha256"
                  (search-bootstrap-binary "bash" (%current-system))))
  (define builder
    (add-text-to-store store "keep-valid-ca-builder.sh" "\
# The gate's files are shared by the build users of successive builds.
umask 000
n=0
if test -e \"$gate/count-$case\"; then read n < \"$gate/count-$case\"; fi
n=$((n + 1))
printf '%s\\n' \"$n\" > \"$gate/count-$case\"
umask 022
printf 'lib %s\\n' \"$n\" > \"$lib\"
printf 'out %s %s\\n' \"$n\" \"$lib\" > \"$out\"
if test -n \"$fail\" && test \"$n\" -ge 2; then exit 1; fi
"))
  (define drv
    (derivation store (string-append "keep-valid-ca-" name)
                shell (list "-e" builder)
                #:outputs '("out" "lib")
                #:sources (list shell builder)
                #:addressing addressing
                #:env-vars `(("gate" . ,gate) ("case" . ,name)
                             ,@(if fail? '(("fail" . "1")) '()))))
  (define failures '())
  (define (expect what ok)
    (unless ok (set! failures (cons what failures)))
    (format #t "  ~a: ~a~%" what (if ok "yes" "NO")))
  (define (info path)
    (let ((info (query-path-info store path)))
      (list (path-info-hash info) (path-info-nar-size info)
            (path-info-registration-time info)
            (path-info-references info))))
  ;; The derivation files that the last build started.
  (define started '())
  (define* (build #:optional (thing (derivation-file-name drv)))
    (let ((other (connect gate)))
      (guard (c ((store-protocol-error? c)
                 (close-connection other)
                 (store-protocol-error-message c)))
        (let ((trace (call-with-output-string
                       (lambda (port)
                         (parameterize ((current-build-output-port port))
                           (build-things other (list thing)))))))
          (set! started (map (cut match:substring <> 1)
                             (list-matches "@ build-started ([^ \n]+)" trace))))
        (close-connection other)
        #t)))

  (let ((result (build)))
    (unless (eq? result #t) (error "the first build failed" result)))
  ;; As root the daemon builds as a build user: the file that the builder
  ;; created in the gate is not root's.
  (when (zero? (getuid))
    (expect "the builder ran as a build user"
            (not (zero? (stat:uid (stat (string-append gate "/count-" name)))))))
  (define resolved
    (find (lambda (file) (not (string=? file (derivation-file-name drv))))
          started))
  (format #t "  resolved derivation: ~a~%" resolved)
  (define lib (realised-output-path store drv "lib"))
  (define out (realised-output-path store drv "out"))
  (format #t "  lib ~a~%  out ~a~%" lib out)
  (let ((other (connect gate)))
    (delete-paths other (list out))
    (close-connection other))
  (when (valid-path? store out) (error "out is still valid"))
  (define lib-before (contents lib))
  (define lib-info-before (info lib))
  (define result (if direct? (build (or resolved (error "no resolved derivation"))) (build)))
  (format #t "  second build: ~a~%" result)
  (if fail?
      (expect "the build fails" (string? result))
      (expect "the build succeeds" (eq? result #t)))
  (expect "lib is valid" (valid-path? store lib))
  (expect "lib is on disk with its contents" (equal? (contents lib) lib-before))
  (expect "lib's registration is unchanged"
          (and (valid-path? store lib) (equal? (info lib) lib-info-before)))
  (unless (or fail? direct?)
    (let ((out (realised-output-path store drv "out"))
          (lib-now (realised-output-path store drv "lib")))
      (format #t "  now: lib ~a~%  now: out ~a~%" lib-now out)
      (expect "out is valid" (and out (valid-path? store out)))
      (expect "lib is valid as the derivation's lib now"
              (and lib-now (valid-path? store lib-now)
                   (file-exists? lib-now)))
      (expect "out names a valid lib"
              (and out (contents out)
                   (string-contains (contents out) lib-now)))))
  (format #t "~a: ~a~%" name (if (null? failures) "pass" "FAIL"))
  (close-connection store)
  (exit (null? failures)))

(match (command-line)
  ((_ gate name) (run gate name)))
