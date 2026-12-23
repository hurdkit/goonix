;; Regression: what a failed build is answered with (see build-failure.sh).
(use-modules (guix store) (guix derivations)
             (gnu packages bootstrap)
             (gcrypt hash) (rnrs bytevectors)
             (srfi srfi-1) (srfi srfi-34))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))

(define* (drv name body #:key (inputs '()) hash (env-vars '()))
  (let ((builder (add-text-to-store store (string-append name ".sh") body)))
    (derivation store name shell (list "-e" builder)
                #:sources (list shell builder) #:inputs inputs
                #:env-vars env-vars
                #:hash hash #:hash-algo (and hash 'sha256))))

(define (fixed name body)
  (drv name body #:hash (sha256 (string->utf8 "expected"))))

;; Build DRVS on a connection of their own with OPTIONS: the status (0 on
;; success), the message and what the daemon sent as build output.
(define (attempt drvs options)
  (let ((other (open-connection (getenv "GUIX_DAEMON_SOCKET")))
        (port (open-output-string)))
    (apply set-build-options other
           (append (list #:use-substitutes? #f #:offload? #f) options))
    (let ((result
           (parameterize ((current-build-output-port port))
             (guard (c ((store-protocol-error? c)
                        (cons (store-protocol-error-status c)
                              (store-protocol-error-message c))))
               (build-derivations other drvs)
               (cons 0 "")))))
      (close-connection other)
      (values (car result) (cdr result) (get-output-string port)))))

(define failures '())

;; Building DRVS with OPTIONS is answered with STATUS.
(define (check name status drvs . options)
  (call-with-values (lambda () (attempt drvs options))
    (lambda (got message output)
      (let ((ok (= status got)))
        (format #t "~a: ~a (status ~a)~%" name (if ok "pass" "FAIL") got)
        (unless ok
          (format #t "  expected status ~a; message ~s; output:~%~a~%"
                  status message output)
          (set! failures (cons name failures)))))))

(define (main-cases)
  (check "missing builder" 100
         (list (derivation store "missing-builder"
                           (string-append (dirname shell) "/no-such-builder") '()
                           #:sources (list shell))))
  (check "builder exits 1" 100 (list (drv "exit-1" "exit 1\n")))
  (check "builder killed" 100 (list (drv "killed" "kill -KILL $$\n")))
  (check "fixed-output builder exits 1" 1 (list (fixed "fixed-exit" "exit 1\n")))
  (check "fixed-output hash mismatch" 1
         (list (fixed "fixed-mismatch" "printf other > \"$out\"\n")))
  (check "output not produced" 1 (list (drv "no-output" ":\n")))
  (check "input rejected" 100
         (list (drv "bad-graph" "echo > \"$out\"\n"
                    #:env-vars '(("exportReferencesGraph" . "graph /etc")))))
  (check "build timeout" 101 (list (drv "slow" "while :; do :; done\n"))
         #:timeout 2)
  (check "silence timeout" 101 (list (drv "silent" "while :; do :; done\n"))
         #:max-silent-time 2)
  (let ((top (drv "top" "echo > \"$out\"\n"
                  #:inputs (list (list (drv "dependency" "exit 1\n"))))))
    (check "failed dependency" 100 (list top)))
  (check "keep going, two failures" 100
         (list (drv "two-a" "exit 1\n") (drv "two-b" "exit 2\n"))
         #:keep-going? #t)
  (check "keep going, timeout and failure" 101
         (list (drv "mixed-slow" "while :; do :; done\n")
               (drv "mixed-exit" "exit 1\n"))
         #:keep-going? #t #:timeout 2)
  (check "keep going, two fixed-output failures" 1
         (list (fixed "fixed-a" "exit 1\n") (fixed "fixed-b" "exit 2\n"))
         #:keep-going? #t)
  (check "keep going, fixed-output and other failure" 100
         (list (fixed "fixed-c" "exit 1\n") (drv "other" "exit 1\n"))
         #:keep-going? #t)
  (check "keep going, failed dependency of fixed-output" 1
         (list (drv "over-fixed" "echo > \"$out\"\n"
                    #:inputs (list (list (fixed "fixed-dependency" "exit 1\n"))))
               (drv "beside" "echo > \"$out\"\n"))
         #:keep-going? #t)
  ;; The daemon runs with --cache-failures.
  (let ((again (drv "remembered" "exit 1\n")))
    (check "failure, first time" 100 (list again))
    (check "failure, remembered" 100 (list again)))
  (let ((again (drv "remembered-rejection" ":\n")))
    (check "rejected output, first time" 1 (list again))
    (check "rejected output, remembered" 100 (list again)))
  (for-each (lambda (code status)
              (check (string-append "build hook exits " code) status
                     (list (drv (string-append "h-hook-exit-" code)
                                "echo > \"$out\"\n"))
                     #:offload? #t))
            '("100" "101" "1" "0" "signal")
            '(100 101 1 1 1)))

(define (disk-cases)
  (let ((full (drv "disk-full" "exit 1\n")))
    (check "failure with the disk full" 1 (list full))
    ;; Not remembered: it may succeed later.
    (check "failure with the disk full, again" 1 (list full))))

(define scenario (getenv "BUILD_FAILURE_SCENARIO"))
(if (string=? scenario "disk") (disk-cases) (main-cases))
(close-connection store)
(if (null? failures)
    (format #t "failed builds, ~a: PASS~%" scenario)
    (begin
      (format #t "failed builds, ~a: FAIL ~s~%" scenario (reverse failures))
      (exit 1)))
