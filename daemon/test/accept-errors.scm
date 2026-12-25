;; The clients of accept-errors.sh.
(use-modules ((guix build syscalls) #:select (fcntl-flock))
             (guix store) (guix tests)
             (ice-9 format)
             (ice-9 ftw)
             (ice-9 threads)
             (srfi srfi-1)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
;; A write on a connection which the daemon closed is an error, not the end of
;; this process.
(sigaction SIGPIPE SIG_IGN)

(define socket (getenv "GUIX_DAEMON_SOCKET"))
(define fixture (getenv "ACCEPT_FIXTURE"))
(define limit (string->number (getenv "ACCEPT_LIMIT")))
(define daemon
  (call-with-input-file (string-append fixture "/daemon.pid") read))

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define (await done? seconds)
  (let loop ((tries (* seconds 20)))
    (or (done?)
        (and (positive? tries)
             (begin (usleep 50000) (loop (- tries 1)))))))

(define (item name)
  (string-append (%store-prefix) "/00000000000000000000000000000000-" name))

(define (serves? store)
  (false-if-exception (begin (valid-path? store (item "none")) #t)))

;; One client: (served . STORE), (refused . MESSAGE) when the daemon says why
;; not, or (gone . KEY) when the connection just ends.
(define (connect)
  (catch #t
    (lambda ()
      (guard (c ((store-protocol-error? c)
                 (cons 'refused (store-protocol-error-message c))))
        (let ((store (open-connection socket)))
          (valid-path? store (item "none"))
          (cons 'served store))))
    (lambda (key . args)
      (cons 'gone key))))

;; A client of its own thread, as it may have to wait.  A pair: its outcome, #f
;; while it waits, and whether it has left.
(define (start-client)
  (let ((client (cons #f #f)))
    (call-with-new-thread (lambda () (set-car! client (connect))))
    client))

(define (is what client)
  (and (car client) (eq? what (car (car client)))))

(define (leave client)
  (when (and (is 'served client) (not (cdr client)))
    (set-cdr! client #t)
    (false-if-exception (close-connection (cdr (car client))))))

(define (descriptors)
  (map string->number
       (scandir (format #f "/proc/~a/fd" daemon) string->number)))

;; The limit which leaves FREE descriptors to open.
(define (limit-leaving free)
  (let ((used (descriptors)))
    (let loop ((number 0) (free free))
      (cond ((memv number used) (loop (+ number 1) free))
            ((zero? free) number)
            (else (loop (+ number 1) (- free 1)))))))

(define (set-limit number)
  (unless (zero? (system* "prlimit" (format #f "--pid=~a" daemon)
                          (format #f "--nofile=~a:" number)))
    (error "prlimit failed")))

;; What a request opens where only FREE descriptors are left, which makes it
;; fail for one number or another of them: nothing of it stays open.
(define (nothing-left what frees request)
  (let* ((results '())
         (left (filter-map
                (lambda (free)
                  (let ((before (length (descriptors))))
                    (set-limit (limit-leaving free))
                    (let ((result (request)))
                      (set-limit limit)
                      (set! results (cons result results))
                      (and (not (await (lambda ()
                                         (= before (length (descriptors))))
                                       10))
                           (list free (- (length (descriptors)) before))))))
                frees)))
    (format #t "  ~a, with ~a free: ~a~%" what frees (reverse results))
    (unless (null? left)
      (format #t "  left open (free how-many): ~a~%" left))
    (expect (string-append what ": nothing stays open") (null? left))))

;; Files of temporary roots of another process than the daemon, which holds
;; them locked: a collection keeps them open while it runs.
(define (foreign-roots count)
  (map (lambda (number)
         (let ((port (open-file
                      (format #f "~a/var/temproots/999999999-~a" fixture number)
                      "w+")))
           (fcntl-flock port 'read-lock)
           port))
       (iota count)))

(define (attempt store proc)
  (catch #t
    (lambda ()
      (guard (c ((store-protocol-error? c) 'refused))
        (proc store)
        'done))
    (lambda (key . args) key)))

(define (limits-change)
  (let ((bystander (cdr (connect))))
    (set-build-options bystander #:use-substitutes? #t #:offload? #f
                       #:substitute-urls '("http://127.0.0.1:1"))
    ;; The request whose helper takes three pipes.
    (nothing-left "asking the substituter" (iota 8 1)
                  (lambda ()
                    (attempt bystander
                             (lambda (store)
                               (substitutable-paths store
                                                    (list (item "none")))))))
    (let ((ports (foreign-roots 8)))
      (nothing-left "a collection" (iota 8 1)
                    (lambda () (attempt bystander live-paths)))
      (expect "a collection runs once there is room again"
              (eq? 'done (attempt bystander live-paths)))
      (for-each close-port ports))
    ;; Accept takes the first free descriptor, the temporary roots the next,
    ;; the database and its log those after.
    (for-each
     (lambda (free)
       (define (one-client)
         (set-limit (limit-leaving free))
         (let ((client (start-client)))
           (await (lambda () (car client)) 20)
           (set-limit limit)
           (leave client)
           ;; The daemon ends its side of the session.
           (sleep 1)
           client))
       (let ((client (one-client)))
         (format #t "  with ~a free: ~s~%" free
                 (and (car client) (not (is 'served client)) (car client)))
         (expect (format #f "with ~a free the client is told why" free)
                 (is 'refused client))
         (expect (format #f "with ~a free the other client notices nothing" free)
                 (serves? bystander))
         ;; SQLite may keep a descriptor of the database for the next
         ;; connection while another one is open: what counts is that no more
         ;; stay open with each client.
         (let ((open (length (descriptors))))
           (one-client)
           (one-client)
           (format #t "  descriptors after one such client ~a, after three ~a~%"
                   open (length (descriptors)))
           (expect (format #f "with ~a free no more stays open with each client"
                           free)
                   (= open (length (descriptors)))))))
     '(1 2 3))
    ;; None free: accept fails.
    (set-limit (limit-leaving 0))
    (let ((client (start-client)))
      (sleep 2)
      (expect "with none free the client waits" (not (car client)))
      (expect "with none free the other client notices nothing" (serves? bystander))
      (set-limit limit)
      (expect "the client which waited is served"
              (await (lambda () (is 'served client)) 20))
      (leave client))
    (false-if-exception (close-connection bystander))))

(if (and (file-exists? "/proc/self/fd")
         (zero? (system "command -v prlimit >/dev/null")))
    (limits-change)
    (format #t "SKIP changing the limit (needs prlimit and /proc)~%"))

(expect "the daemon still serves" (is 'served (let ((client (start-client)))
                                                (await (lambda () (car client)) 20)
                                                client)))
(force-output)
;; Threads may still wait for a daemon which does not answer.
(primitive-_exit (if (zero? failures) 0 1))
