;; Regression: what a failed build is answered with (see build-failure.sh).
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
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

;; C++ buildPaths: "build of `a', `b' failed", in the order of the names.
(define (failed-message drvs)
  (string-append
   "build of "
   (string-join (map (lambda (name) (string-append "`" name "'"))
                     (sort (map derivation-file-name drvs) string<?))
                ", ")
   " failed"))

;; Building DRVS with OPTIONS is answered with STATUS and a message naming the
;; derivations NAMED, and the build output holds each string of OUTPUT.
(define* (check name status drvs #:key (options '()) (named drvs) (output '()))
  (call-with-values (lambda () (attempt drvs options))
    (lambda (got message text)
      (let* ((expected (failed-message named))
             (missing (remove (lambda (part) (string-contains text part))
                              output))
             (ok (and (= status got) (string=? expected message)
                      (null? missing))))
        (format #t "~a: ~a (status ~a)~%" name (if ok "pass" "FAIL") got)
        (unless ok
          (format #t "  expected status ~a, message ~s, output with ~s~%"
                  status expected missing)
          (format #t "  got message ~s; output:~%~a~%" message text)
          (set! failures (cons name failures)))))))

;; What C++ prints and traces for a failed goal.
(define (says drv . parts)
  (apply string-append "builder for `" (derivation-file-name drv) "' " parts))
(define (traces drv . parts)
  (apply string-append "@ build-failed " (derivation-file-name drv) " - " parts))
(define (built drv how)
  (list (says drv how) (traces drv "1 " (says drv how))))

;; C++ inputsRealised, printed by a goal whose dependencies failed.
(define (cannot drv count)
  (string-append "cannot build derivation `" (derivation-file-name drv) "': "
                 (number->string count) " dependencies couldn't be built"))

(define (timed-out drv after)
  (list (string-append "building of `" (derivation-file-name drv)
                       "' timed out after " after)
        (traces drv "timeout")))

(define (main-cases)
  (let ((missing (derivation store "missing-builder"
                             (string-append (dirname shell) "/no-such-builder")
                             '() #:sources (list shell))))
    (check "missing builder" 100 (list missing)
           #:output (built missing "failed with exit code 1")))
  (let ((d (drv "exit-3" "exit 3\n")))
    (check "builder exits 3" 100 (list d)
           #:output (built d "failed with exit code 3")))
  (let ((d (drv "killed" "kill -KILL $$\n")))
    (check "builder killed" 100 (list d)
           #:output (built d "failed due to signal 9 (Killed)")))
  (let ((d (fixed "fixed-exit" "exit 1\n")))
    (check "fixed-output builder exits 1" 1 (list d)
           #:output (built d "failed with exit code 1")))
  (let ((d (fixed "fixed-mismatch" "printf other > \"$out\"\n")))
    (check "fixed-output hash mismatch" 1 (list d)
           #:output (list (string-append "@ hash-mismatch "
                                         (derivation->output-path d) " sha256 ")
                          (string-append
                           "hash mismatch for store item '"
                           (derivation->output-path d) "'")
                          (traces d "1 "))))
  (let ((d (drv "no-output" ":\n")))
    (check "output not produced" 1 (list d)
           #:output (list (says d "failed to produce output path `"
                                (derivation->output-path d) "'")
                          (traces d "1 "))))
  (let ((d (drv "bad-graph" "echo > \"$out\"\n"
                #:env-vars '(("exportReferencesGraph" . "graph /etc")))))
    (check "input rejected" 100 (list d) #:output (list (traces d "0 "))))
  (let ((d (drv "slow" "while :; do :; done\n")))
    (check "build timeout" 101 (list d) #:options '(#:timeout 2)
           #:output (timed-out d "2 seconds")))
  (let ((d (drv "silent" "while :; do :; done\n")))
    (check "silence timeout" 101 (list d) #:options '(#:max-silent-time 2)
           #:output (timed-out d "2 seconds of silence")))
  (let* ((dependency (drv "dependency" "exit 1\n"))
         (top (drv "top" "echo > \"$out\"\n"
                   #:inputs (list (list dependency)))))
    (check "failed dependency" 100 (list top)
           #:output (cons (cannot top 1)
                          (built dependency "failed with exit code 1"))))
  (let ((a (drv "two-a" "exit 1\n"))
        (b (drv "two-b" "exit 2\n")))
    (check "keep going, two failures" 100 (list a b)
           #:options '(#:keep-going? #t)
           #:output (append (built a "failed with exit code 1")
                            (built b "failed with exit code 2"))))
  (let ((slow (drv "mixed-slow" "while :; do :; done\n"))
        (quick (drv "mixed-exit" "exit 1\n")))
    (check "keep going, timeout and failure" 101 (list slow quick)
           #:options '(#:keep-going? #t #:timeout 2)))
  (check "keep going, two fixed-output failures" 1
         (list (fixed "fixed-a" "exit 1\n") (fixed "fixed-b" "exit 2\n"))
         #:options '(#:keep-going? #t))
  (check "keep going, fixed-output and other failure" 100
         (list (fixed "fixed-c" "exit 1\n") (drv "other" "exit 1\n"))
         #:options '(#:keep-going? #t))
  (let* ((over (drv "over-fixed" "echo > \"$out\"\n"
                    #:inputs (list (list (fixed "fixed-dependency" "exit 1\n")))))
         (beside (drv "beside" "echo > \"$out\"\n")))
    (check "keep going, failed dependency of fixed-output" 1 (list over beside)
           #:options '(#:keep-going? #t) #:named (list over)))
  ;; Three derivations wait, one behind the other, for one that fails.
  (let* ((bottom (drv "chain-bottom" "exit 1\n"))
         (lower (drv "chain-lower" "echo > \"$out\"\n"
                     #:inputs (list (list bottom))))
         (upper (drv "chain-upper" "echo > \"$out\"\n"
                     #:inputs (list (list lower))))
         (top (drv "chain-top" "echo > \"$out\"\n"
                   #:inputs (list (list upper)))))
    (check "keep going, failed dependency of a chain" 100 (list top)
           #:options '(#:keep-going? #t)
           #:output (append (list (cannot lower 1) (cannot upper 1) (cannot top 1))
                            (built bottom "failed with exit code 1"))))
  (let* ((bottom (drv "plain-bottom" "exit 1\n"))
         (lower (drv "plain-lower" "echo > \"$out\"\n"
                     #:inputs (list (list bottom))))
         (upper (drv "plain-upper" "echo > \"$out\"\n"
                     #:inputs (list (list lower)))))
    (check "failed dependency of a chain" 100 (list upper)
           #:output (list (cannot lower 1) (cannot upper 1))))
  (let* ((a (drv "pair-a" "exit 1\n"))
         (b (drv "pair-b" "exit 2\n"))
         (top (drv "pair-top" "echo > \"$out\"\n"
                   #:inputs (list (list a) (list b)))))
    (check "keep going, two failed dependencies" 100 (list top)
           #:options '(#:keep-going? #t)
           #:output (list (cannot top 2))))
  ;; The daemon runs with --cache-failures.
  (let ((again (drv "remembered" "exit 1\n")))
    (check "failure, first time" 100 (list again))
    (check "failure, remembered" 100 (list again)
           #:output (list (string-append
                           "builder for `" (derivation->output-path again)
                           "' failed previously (cached)")
                          (traces again "cached"))))
  (let ((again (drv "remembered-rejection" ":\n")))
    (check "rejected output, first time" 1 (list again))
    (check "rejected output, remembered" 100 (list again)
           #:output (list (traces again "cached"))))
  (for-each
   (lambda (code status output)
     (let ((d (drv (string-append "h-hook-exit-" code) "echo > \"$out\"\n")))
       (check (string-append "build hook exits " code) status (list d)
              #:options '(#:offload? #t) #:output (output d))))
   '("100" "101" "1" "0" "signal")
   '(100 101 1 1 1)
   (list (lambda (d) (list (traces d "1 " (says d "failed with exit code 100"))))
         (lambda (d) (list (traces d "timeout")))
         (lambda (d) (list (string-append
                            "@ hook-failed " (derivation-file-name d) " - 256 "
                            (says d "failed with exit code 1"))))
         (lambda (d) (list (string-append
                            "@ hook-failed " (derivation-file-name d) " - 0 "
                            (says d "failed to produce output path `"
                                  (derivation->output-path d) "'"))))
         (lambda (d) (list (string-append
                            "@ hook-failed " (derivation-file-name d) " - 9 "
                            (says d "failed due to signal 9 (Killed)")))))))

;; C++ handleChildOutput: a builder whose output passes build-max-log-size is
;; killed, and that counts as a timeout.
(define (too-long-a-log drv)
  (list (string-append "building of `" (derivation-file-name drv)
                       "' killed after writing more than 1000 bytes of log output")
        (traces drv "timeout")))

(define (log-cases)
  (define chatter
    (string-append
     "i=0; while test $i -lt 200; do"
     " echo 0123456789012345678901234567890123456789; i=$((i+1)); done\n"
     "echo > \"$out\"\n"))
  (let ((d (drv "log-over" chatter)))
    (check "log over the limit" 101 (list d) #:options '(#:max-log-size 1000)
           #:output (too-long-a-log d))
    (let ((registered? (valid-path? store (derivation->output-path d))))
      (format #t "log over the limit, output not registered: ~a~%"
              (if registered? "FAIL" "pass"))
      (when registered?
        (set! failures (cons "log over the limit, output registered" failures)))))
  ;; The time limit only ends the run against a daemon without the log limit.
  (let ((d (drv "log-over-then-busy"
                (string-append chatter "while :; do :; done\n"))))
    (check "log over the limit, builder goes on" 101 (list d)
           #:options '(#:max-log-size 1000 #:timeout 10)
           #:output (too-long-a-log d)))
  (let ((d (drv "log-within" chatter #:env-vars '(("within" . "1")))))
    (call-with-values (lambda () (attempt (list d) '(#:max-log-size 100000)))
      (lambda (status message text)
        (let ((ok (= status 0)))
          (format #t "log within the limit: ~a (status ~a)~%"
                  (if ok "pass" "FAIL") status)
          (unless ok
            (format #t "  got message ~s; output:~%~a~%" message text)
            (set! failures (cons "log within the limit" failures)))))))
  (let ((d (drv "h-hook-log" "echo > \"$out\"\n")))
    (check "build hook over the log limit" 101 (list d)
           #:options '(#:offload? #t #:max-log-size 1000)
           #:output (too-long-a-log d))))

(define (disk-cases)
  (let ((full (drv "disk-full" "exit 1\n")))
    (check "failure with the disk full" 1 (list full)
           #:output (list (string-append "note: build failure may have been "
                                         "caused by lack of free disk space")))
    ;; Not remembered: it may succeed later.
    (check "failure with the disk full, again" 1 (list full)
           #:output (built full "failed with exit code 1"))))

(define scenario (getenv "BUILD_FAILURE_SCENARIO"))
(cond ((string=? scenario "disk") (disk-cases))
      ((string=? scenario "sandbox-log") (log-cases))
      (else (main-cases) (log-cases)))
(close-connection store)
(if (null? failures)
    (format #t "failed builds, ~a: PASS~%" scenario)
    (begin
      (format #t "failed builds, ~a: FAIL ~s~%" scenario (reverse failures))
      (exit 1)))
