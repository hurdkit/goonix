;; HS-12 goal-sharing mode rule: goals are shared only between Normal-mode
;; requests.  A check asked for while another client's first build of the
;; derivation runs does not attach to that goal and "succeed" without checking
;; anything: the outputs are not there, and it is refused, as C++ refuses it.
;; Asked again after the build, it runs the builder, and one which is not
;; deterministic makes it fail.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (ice-9 threads) (ice-9 rdelim)
             (ice-9 textual-ports) (srfi srfi-1) (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define fixture (getenv "HS12_GOAL_FIXTURE"))

(define (marker name)
  (call-with-output-file (string-append fixture "/" name)
    (lambda (port) (display "done" port) (newline port))))

(define (wait-marker name)
  (let loop ()
    (unless (file-exists? (string-append fixture "/" name))
      (usleep 5000) (loop))))

(define (release)
  (call-with-output-file (string-append fixture "/release-builder")
    (lambda (port) (display "release" port) (newline port))))

(%graft? #f)
(define a (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options a #:use-substitutes? #f #:offload? #f #:max-build-jobs 2)
(define shell (add-to-store a "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))

;; A non-deterministic builder: it writes its own PID ($$) to $out, so the second
;; build produces a different output.  Only bash builtins are used (the builder
;; PATH is /path-not-set).  The first build blocks until released, so that B's
;; first check arrives while A's goal runs.
(define script
  (add-text-to-store a "goal-mode-builder.sh"
    (string-append
      "printf started >> '" fixture "/builder-runs'\n"
      "if test -e '" fixture "/first-started'; then\n"
      "  : second build\n"
      "else\n"
      "  printf first > '" fixture "/first-started'\n"
      "  while ! test -e '" fixture "/release-builder'; do\n"
      "    read -t 1 _ < '" fixture "/tick' || true\n"
      "  done\n"
      "fi\n"
      "printf '%s' \"$$\" > \"$out\"\n")))
(define drv (derivation a "goal-mode-nondet" shell (list "-e" script)
                        #:sources (list shell script)))
(define out (derivation->output-path drv))

;; A builds normally in a thread; its builder blocks until released.
(define build-a-thread
  (call-with-new-thread
    (lambda ()
      (guard (c (#t (marker "build-a-failed")))
        (build-derivations a (list drv))
        (marker "build-a-done")))))
(wait-marker "first-started")

;; B asks for a CHECK of the same derivation while A's normal goal runs.
(define b (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options b #:use-substitutes? #f #:offload? #f #:max-build-jobs 2)

(define (check-by-b)
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-things b (list (derivation-file-name drv)) (build-mode check))
    #f))

(define early-answer 'none)
(define check-b-thread
  (call-with-new-thread
    (lambda ()
      (set! early-answer (check-by-b)))))

;; The answer comes while A's builder still waits.  A daemon which held B
;; until A ended is let go after a minute, and fails below.
(let loop ((tries 12000))
  (when (and (eq? early-answer 'none) (positive? tries))
    (usleep 5000)
    (loop (- tries 1))))
(define answered-early? (not (eq? early-answer 'none)))
(release)
(join-thread build-a-thread)
(join-thread check-b-thread)

(define (builder-runs)
  (call-with-input-file (string-append fixture "/builder-runs") get-string-all))

(assert (not (file-exists? (string-append fixture "/build-a-failed"))) "A normal build failed")
(assert (file-exists? (string-append fixture "/build-a-done")) "A normal build did not finish")
(assert answered-early? "B's check was not answered while A's build ran")
(assert early-answer "B check attached to A's normal goal and succeeded without checking")
(assert (string-contains early-answer "is missing outputs")
        (string-append "B's check was refused for another reason: " early-answer))
(assert (string=? (builder-runs) "started")
        (string-append "the refused check ran the builder (builder-runs=" (builder-runs) ")"))

;; With A's output there, the check really runs and FAILS on the
;; non-deterministic builder.
(define late-answer (check-by-b))
(assert late-answer "B check after the build succeeded on a non-deterministic builder")
(assert (string-contains late-answer "deterministic")
        "B check failure is not the non-determinism error")
(assert (string=? (builder-runs) "startedstarted")
        (string-append "builder did not run twice (builder-runs=" (builder-runs) ")"))
;; A's normal output remains valid (check mode does not register).
(assert (valid-path? a out) "A's normal output became invalid after the check")
(close-connection b)
(close-connection a)
(format #t "HS-12 goal mode rule: PASS~%")
(force-output)
(primitive-exit 0)