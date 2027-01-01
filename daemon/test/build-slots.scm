;; A build slot is held only while this daemon runs a builder or a
;; substituter.  A client whose outputs are already valid, a client
;; waiting on another client's goal and a client waiting on an output
;; lock held elsewhere hold no slot.  A daemon-owned goal holds its
;; slot for as long as its builder runs, even after the client that
;; started it has gone.
;;
;; HS_BUILD_SLOTS_SCENARIO selects one scenario; each runs against a
;; fresh daemon, so the raised limit of one scenario cannot leak into
;; the next.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (ice-9 threads) (ice-9 rdelim)
             (ice-9 textual-ports) (srfi srfi-1) (srfi srfi-34))
(define fixture (getenv "HS_BUILD_SLOTS_FIXTURE"))
(define scenario (getenv "HS_BUILD_SLOTS_SCENARIO"))
(define (wait-for name seconds)
  (let loop ((n 0))
    (when (>= n (* seconds 10))
      (error "timed out waiting for" name))
    (unless (file-exists? (string-append fixture "/" name))
      (usleep 100000)
      (loop (+ n 1)))))
(define (release name)
  (call-with-output-file (string-append fixture "/release-" name)
    (lambda (port) (display "release\n" port))))
;; How many times a builder script has run (one appended line per
;; run); the file is created by the builder itself.
(define (runs-count name)
  (let ((path (string-append fixture "/" name "-runs")))
    (if (file-exists? path)
        (call-with-input-file path
          (lambda (port)
            (count (lambda (line) (not (string=? line "")))
                   (string-split (get-string-all port) #\newline))))
        0)))
;; Release the builders and fail unless OUTPUT becomes valid in thirty seconds.
(define (wait-for-output output what)
  (let loop ((n 0))
    (unless (valid-path? warm output)
      (when (> n 300)
        (release "x")
        (release "y")
        (error what))
      (usleep 100000)
      (loop (+ n 1)))))
;; Fail if NAME-started appears within the window; the attempt has
;; already been issued, so absence here is the observable bound.
(define (assert-not-started name seconds)
  (let loop ((n 0))
    (when (file-exists? (string-append fixture "/" name "-started"))
      (error name "started while both slots were held"))
    (when (< n (* seconds 10))
      (usleep 100000)
      (loop (+ n 1)))))
(define (open-slots n)
  (let ((s (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options s #:use-substitutes? #f #:offload? #f
                       #:max-build-jobs n)
    s))
;; A client which takes substitutes.
(define (open-substituting n)
  (let ((s (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options s #:use-substitutes? #t #:offload? #f
                       #:substitute-urls (%test-substitute-urls)
                       #:max-build-jobs n)
    s))
;; One whose fetches do not count among its jobs either.
(define (open-downloader n)
  (let ((s (open-substituting n))
        (set-options
         (hashq-ref (module-ref (resolve-module '(guix store)) '%client-stubs)
                    'set-options)))
    (set-options s #:keep-failed? #f #:keep-going? #f #:fallback? #f
                 #:verbosity 0 #:offload? #f #:build-verbosity 0 #:log-type 0
                 #:print-build-trace #t #:use-substitutes? #t
                 #:settings '(("build-separate-download-slots" . "true")))
    s))
(%graft? #f)
;; The warm connection only adds inputs to the store, except in
;; valid-first where it pre-builds Y.  In zero-limit it must not
;; raise the daemon-wide limit above the daemon's --max-jobs=0, or
;; the must-local builder would be admitted by the raised limit
;; instead of by the zero-limit exemption.
(define warm (open-slots (if (string=? scenario "zero-limit") 0 1)))
(define shell (add-to-store warm "bash" #t "sha256"
                 (search-bootstrap-binary "bash" (%current-system))))
(define (blocked-builder name)
  (let ((script
         (add-text-to-store warm (string-append "slot-" name "-builder.sh")
           (string-append
             "printf 'run\\n' >> '" fixture "/" name "-runs'\n"
             "printf started > '" fixture "/" name "-started'\n"
             "while ! test -e '" fixture "/release-" name "'; do\n"
             "  if read -t 1 _ < '" fixture "/tick'; then :; fi\n"
             "done\n"
             "printf done > $out\n"))))
    (derivation warm (string-append "slot-" name) shell (list "-e" script)
                #:sources (list shell script))))
(define (plain-builder name text)
  (let ((script
         (add-text-to-store warm (string-append "slot-" name "-builder.sh")
           (string-append "printf '" text "' > $out\n"))))
    (derivation warm (string-append "slot-" name) shell (list "-e" script)
                #:sources (list shell script))))
(define (build s drv)
  (guard (condition ((store-protocol-error? condition)
                     (error "build failed"
                            (store-protocol-error-message condition))))
    (build-derivations s (list drv))))
;; A client whose connection ends: shutdown(2) ends the socket itself, where a
;; close(2) of a port another thread is reading does not - the blocked read
;; keeps the socket open, and the daemon sees no end until it returns.
(define (disconnect s)
  (guard (ignored (#t #t)) (shutdown (store-connection-socket s) 2))
  (guard (ignored (#t #t)) (close-connection s)))
(case (string->symbol scenario)
  ;; With no daemon limit, each client gets a builder even if the first
  ;; sets its own limit to one.  Neither can finish until both have run.
  ((default-jobs mixed-jobs)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define a (open-slots (and (string=? scenario "mixed-jobs") 1)))
   (define b (open-slots #f))
   (define t-a (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (define t-b (begin-thread (build b y)))
   (wait-for "y-started" 30)
   (release "x")
   (release "y")
   (join-thread t-a)
   (join-thread t-b)
   (unless (and (valid-path? warm (derivation->output-path x))
                (valid-path? warm (derivation->output-path y))
                (= 1 (runs-count "x")) (= 1 (runs-count "y")))
     (error "expected two successful builds, once each"))
   (format #t "build slots: clients build side by side by default: PASS~%"))
  ;; Limit 1: A builds X, blocked.  B asks for Y, already valid (built
  ;; beforehand): B returns while A is still blocked.
  ((valid-first)
   (define x (blocked-builder "x"))
   (define y (plain-builder "y" "y"))
   (build warm y)
   (define a (open-slots 1))
   (define b (open-slots 1))
   (define t (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (build b y)
   (release "x")
   (join-thread t)
   (format #t "build slots: valid outputs need no slot: PASS~%"))
  ;; Limit 2: A builds X, blocked.  B attaches to X's goal.  C asks for
  ;; unrelated Y: Y's builder starts while X is still blocked.
  ((waiter-free)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define a (open-slots 2))
   (define b (open-slots 2))
   (define c (open-slots 2))
   (define t-a (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (define t-b (begin-thread (build b x)))
   (usleep 500000)
   (define t-c (begin-thread (build c y)))
   (wait-for "y-started" 30)
   (release "x")
   (release "y")
   (join-thread t-a)
   (join-thread t-b)
   (join-thread t-c)
   (format #t "build slots: a goal waiter holds no slot: PASS~%"))
  ;; Limit 2: A builds X, blocked.  B attaches to X's goal.  A (the
  ;; client that started the goal) disconnects; the daemon-owned goal
  ;; keeps building.  C attaches to the same orphaned goal.  D asks
  ;; for unrelated Y: at the tip the orphan's builder holds exactly
  ;; one slot, so Y's builder takes the second and starts.  E then
  ;; asks for a third build Z: both slots are held by running
  ;; builders (the orphan X and Y), so Z must not start until X is
  ;; released -- the upper bound that proves the orphan counts.
  ;; At the parent the slots belong to the jobs: B's and C's waiter
  ;; jobs hold both, so Y never starts and the wait below times out.
  ((owner-gone)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 2))
   (define b (open-slots 2))
   ;; A's connection ends here: shutdown(2) sends the end at once, where
   ;; a close(2) of a port another thread is reading leaves the socket
   ;; open until that read returns.  The margin is for the daemon.
   (define t-a (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (define t-b (begin-thread (build b x)))
   (usleep 500000)
   (disconnect a)
   (usleep 2000000)
   (define c (open-slots 2))
   (define t-c (begin-thread (build c x)))
   (usleep 500000)
   (define d (open-slots 2))
   (define t-d (begin-thread (build d y)))
   (wait-for "y-started" 30)
   ;; The orphan is still the one running builder for X: its script
   ;; has run exactly once (no waiter restarted it).
   (unless (= (runs-count "x") 1)
     (error "orphan builder for x did not run exactly once" (runs-count "x")))
   (define e (open-slots 2))
   (define t-e (begin-thread (build e z)))
   (assert-not-started "z" 5)
   (unless (= (runs-count "x") 1)
     (error "orphan builder for x stopped or restarted" (runs-count "x")))
   (release "x")
   (wait-for "z-started" 30)
   (release "y")
   (release "z")
   (join-thread t-b)
   (join-thread t-c)
   (join-thread t-d)
   (join-thread t-e)
   (format #t "build slots: an orphaned goal keeps its slot: PASS~%"))
  ;; Limit 2: A builds Y (blocked builder); its daemon-owned worker
  ;; holds Y's output lock and one slot.  B builds Y in Check mode,
  ;; which runs its own build instead of attaching to A's goal, so B
  ;; waits on Y's output lock holding no slot.  C asks for unrelated
  ;; Z: Z's builder takes the second slot and starts.  At the parent
  ;; B's job holds a slot while it waits on the lock, both slots are
  ;; taken, and Z never starts.
  ((lock-held)
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 2))
   (define b (open-slots 2))
   (define c (open-slots 2))
   (define t-a (begin-thread (build a y)))
   (wait-for "y-started" 30)
   (define t-b
     (begin-thread
       (guard (ignored (#t #t))
         (build-derivations b (list y) (build-mode check)))))
   (usleep 1000000)
   (define t-c (begin-thread (build c z)))
   (wait-for "z-started" 30)
   (release "y")
   (release "z")
   (join-thread t-a)
   (join-thread t-b)
   (join-thread t-c)
   (format #t "build slots: waiting on an output lock holds no slot: PASS~%"))
  ;; Limit 1: A builds X, blocked.  B builds Y and waits for the slot.  C
  ;; fetches the output of Y: B waits holding no lock, so the output arrives
  ;; while X still runs, and B then has nothing left to build.
  ((queued-substitute)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define a (open-slots 1))
   (define b (open-slots 1))
   (define c (open-downloader 1))
   (define output (derivation->output-path y))
   (with-derivation-substitute y "substituted\n"
     (let ((t-a (begin-thread (build a x))))
       (wait-for "x-started" 30)
       (let ((t-b (begin-thread (build b y))))
         (usleep 2000000)
         (let ((t-c (begin-thread (build-things c (list output)))))
           (wait-for-output output "a build waiting for a slot held back a substitute")
           (join-thread t-c))
         (release "x")
         (join-thread t-b))
       (join-thread t-a)))
   (unless (= (runs-count "y") 0)
     (error "a substituted output was built as well" (runs-count "y")))
   (format #t "build slots: a waiting build holds no lock: PASS~%"))
  ;; Limit 1: A builds X, blocked.  B asks for Y, which has a substitute: it
  ;; arrives while X runs, a fetch taking no build slot.
  ((download-free)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define a (open-slots 1))
   (define b (open-substituting 1))
   (define output (derivation->output-path y))
   (with-derivation-substitute y "substituted\n"
     (let ((t-a (begin-thread (build a x))))
       (wait-for "x-started" 30)
       (let ((t-b (begin-thread (build b y))))
         (wait-for-output output "a download waited for another client's build")
         (join-thread t-b))
       (release "x")
       (join-thread t-a)))
   (format #t "build slots: a download takes no build slot: PASS~%"))
  ;; Limit 1: A builds X, blocked; B asks for Y and then C for Z.  Y gets the
  ;; slot first.
  ((queue-order)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 1))
   (define b (open-slots 1))
   (define c (open-slots 1))
   (define t-a (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (define t-b (begin-thread (build b y)))
   (usleep 2000000)
   (define t-c (begin-thread (build c z)))
   (usleep 2000000)
   (release "x")
   (wait-for "y-started" 30)
   (assert-not-started "z" 3)
   (release "y")
   (wait-for "z-started" 30)
   (release "z")
   (join-thread t-a)
   (join-thread t-b)
   (join-thread t-c)
   (format #t "build slots: waiters are served in the order of arrival: PASS~%"))
  ;; Limit 1: H builds X, blocked.  A, with one job, asks for V and W, then B
  ;; for U and then C for Z.  The clients take turns: after X the slot goes to V
  ;; or W, then to U, then to Z, and the other of A's two comes last.  Served by
  ;; arrival alone, A's second build would come before Z.
  ((queue-turns)
   (define x (blocked-builder "x"))
   (define mine (map blocked-builder '("v" "w")))
   (define u (blocked-builder "u"))
   (define z (blocked-builder "z"))
   (define h (open-slots 1))
   (define a (open-slots 1))
   (define b (open-slots 1))
   (define c (open-slots 1))
   (define (started)
     (filter (lambda (name)
               (file-exists? (string-append fixture "/" name "-started")))
             '("v" "w" "u" "z")))
   (define (next seen)
     (let loop ((tries 0))
       (let ((new (lset-difference string=? (started) seen)))
         (cond ((= (length new) 1) (car new))
               ((pair? new) (error "more than one build started at once" new))
               (else
                (when (> tries 300) (error "no further build started" seen))
                (usleep 100000)
                (loop (+ tries 1)))))))
   (define t-h (begin-thread (build h x)))
   (wait-for "x-started" 30)
   (define t-a (begin-thread (build-derivations a mine)))
   (usleep 2000000)
   (define t-b (begin-thread (build b u)))
   (usleep 2000000)
   (define t-c (begin-thread (build c z)))
   (usleep 2000000)
   (release "x")
   (let loop ((served '()))
     (if (< (length served) 3)
         (let ((name (next served)))
           (release name)
           (loop (append served (list name))))
         (unless (and (member (car served) '("v" "w"))
                      (equal? (cdr served) '("u" "z")))
           (error "the clients which wait did not take turns" served))))
   (for-each release '("v" "w" "u" "z"))
   (join-thread t-h)
   (join-thread t-a)
   (join-thread t-b)
   (join-thread t-c)
   (format #t "build slots: the clients which wait take turns: PASS~%"))
  ;; Limit 1: A builds X, blocked.  B asks for Y and goes away; C asks for Z.
  ;; The slot goes to Z, and Y never starts.
  ((queue-gone)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 1))
   (define b (open-slots 1))
   (define c (open-slots 1))
   (define t-a (begin-thread (build a x)))
   (wait-for "x-started" 30)
   (define t-b (begin-thread (guard (ignored (#t #t)) (build b y))))
   (usleep 2000000)
   (disconnect b)
   (usleep 2000000)
   (define t-c (begin-thread (build c z)))
   (usleep 1000000)
   (release "x")
   (wait-for "z-started" 30)
   (release "z")
   (join-thread t-a)
   (join-thread t-c)
   (unless (= (runs-count "y") 0)
     (error "the build of a client which had gone ran" (runs-count "y")))
   (format #t "build slots: a waiter whose client is gone leaves the line: PASS~%"))
  ;; Limit 1: A builds X, blocked.  B, with one job, asks for two builds and
  ;; for a path with a substitute: its builds wait for the slot without holding
  ;; its job, so the path arrives while X runs.
  ((queue-own-download)
   (define x (blocked-builder "x"))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define d (plain-builder "d" "d"))
   (define a (open-slots 1))
   (define b (open-substituting 1))
   (define output (derivation->output-path d))
   (with-derivation-substitute d "substituted\n"
     (let ((t-a (begin-thread (build a x))))
       (wait-for "x-started" 30)
       (let ((t-b (begin-thread (build-derivations b (list y z d)))))
         (wait-for-output output "a client's waiting builds held back its download")
         (release "x")
         (release "y")
         (release "z")
         (join-thread t-b))
       (join-thread t-a)))
   (format #t "build slots: a waiting build holds none of its client's jobs: PASS~%"))
  ;; A holds three slots.  B, with one job, asks for Y and Z, which wait.  Two
  ;; of A's end: B still runs one job at a time.
  ((limit-client)
   (define held (map blocked-builder '("x" "v" "w")))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 3))
   (define b (open-slots 1))
   (define t-a (begin-thread (build-derivations a held)))
   (wait-for "x-started" 30)
   (wait-for "v-started" 30)
   (wait-for "w-started" 30)
   (define t-b (begin-thread (build-derivations b (list y z))))
   (usleep 2000000)
   (release "v")
   (release "w")
   (wait-for "y-started" 30)
   (assert-not-started "z" 3)
   (release "y")
   (wait-for "z-started" 30)
   (release "z")
   (release "x")
   (join-thread t-a)
   (join-thread t-b)
   (format #t "build slots: a client's own limit holds for what waited: PASS~%"))
  ;; A request with four jobs raises the limit only while it runs: afterwards
  ;; B and C, with one job each, build one at a time, the daemon's own limit.
  ((limit-falls)
   (define w (plain-builder "w" "w"))
   (define y (blocked-builder "y"))
   (define z (blocked-builder "z"))
   (define a (open-slots 4))
   (build a w)
   (define b (open-slots 1))
   (define c (open-slots 1))
   (define t-b (begin-thread (build b y)))
   (wait-for "y-started" 30)
   (define t-c (begin-thread (build c z)))
   (assert-not-started "z" 5)
   (release "y")
   (wait-for "z-started" 30)
   (release "z")
   (join-thread t-b)
   (join-thread t-c)
   (format #t "build slots: a request's limit ends with it: PASS~%"))
  ;; Limit 0 (the harness starts this scenario's daemon with
  ;; --max-jobs=0): a derivation that must build here
  ;; (preferLocalBuild) builds; an ordinary derivation is refused.
  ((zero-limit)
   (define local-script
     (add-text-to-store warm "slot-local-builder.sh"
       "printf local > $out\n"))
   (define must-local
     (derivation warm "slot-must-local" shell (list "-e" local-script)
                 #:sources (list shell local-script)
                 #:env-vars `(("preferLocalBuild" . "1"))))
   (define ordinary (plain-builder "y" "y"))
   (define z (open-slots 0))
   (build z must-local)
   (unless (valid-path? z (derivation->output-path must-local))
     (error "preferLocalBuild derivation did not build at limit 0"))
   (define refused
     (guard (condition ((store-protocol-error? condition)
                        (store-protocol-error-message condition))
                         (#t #f))
       (build-derivations z (list ordinary))
       #f))
   (unless (and refused
                (string-contains refused "unable to start any build"))
     (error "ordinary derivation was not refused at limit 0" refused))
   ;; A must-build-locally top-level derivation with an ordinary
   ;; input that still has to build cannot make progress at zero:
   ;; the input's slot take fails the request, as in C++.
   (define dependent-script
     (add-text-to-store warm "slot-dependent-builder.sh"
       "printf dependent > $out\n"))
   (define dependent-top
     (derivation warm "slot-dependent-top" shell (list "-e" dependent-script)
                 #:sources (list shell dependent-script)
                 #:inputs (list (derivation-input ordinary '("out")))
                 #:env-vars `(("preferLocalBuild" . "1"))))
   (define dependent-refused
     (guard (condition ((store-protocol-error? condition)
                        (store-protocol-error-message condition))
                         (#t #f))
       (build-derivations z (list dependent-top))
       #f))
   (unless (and dependent-refused
                (string-contains dependent-refused "unable to start any build"))
     (error "dependent must-local build was not refused at limit 0"
            dependent-refused))
   (when (valid-path? z (derivation->output-path ordinary))
     (error "ordinary input built at limit 0 behind a must-local top"))
   (format #t "build slots: must-build-locally runs at a zero limit, ordinary refused: PASS~%"))
  (else
   (error "unknown scenario" scenario)))
(close-connection warm)
