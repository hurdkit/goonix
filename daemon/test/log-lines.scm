;;; What the daemon says on standard error comes a whole line to a write, so
;;; that neither another writer nor the end of the process can cut it.  The
;;; daemons started here have a datagram socket as standard error, which gives
;;; each of their writes as a message of its own.
;;;
;;; Usage: log-lines.scm LAUNCHER DAEMON

(use-modules (guix store)
             (ice-9 iconv)
             (ice-9 match)
             (rnrs bytevectors)
             (srfi srfi-1))

(define-values (launcher daemon)
  (match (command-line)
    ((_ launcher daemon) (values launcher daemon))))

(define socket-name (getenv "GUIX_DAEMON_SOCKET"))

(define pair (socketpair AF_UNIX SOCK_DGRAM 0))
(define for-daemon (car pair))
(define from-daemon (cdr pair))

;; The writes of the daemon at hand, the latest first.
(define writes '())

(define (take-writes! microseconds)
  "Add to WRITES what was written, until MICROSECONDS pass without more."
  (match (select (list from-daemon) '() '() 0 microseconds)
    ((() _ _) #t)
    (_ (let* ((buffer (make-bytevector 65536))
              (size (recv! from-daemon buffer))
              (text (make-bytevector size)))
         (bytevector-copy! buffer 0 text 0 size)
         (set! writes (cons (bytevector->string text "ISO-8859-1") writes))
         (take-writes! microseconds)))))

(define (whole? write)
  "Is WRITE a line of the daemon's, or several, from start to end?"
  (and (string-suffix? "\n" write)
       (or (string-prefix? "guix-daemon" write)
           (string-prefix? "error: " write))))

(define (broken)
  (count (negate whole?) writes))

(define (first-write)
  (and (pair? writes) (last writes)))

(define failed? #f)

(define (result ok? name . details)
  (unless ok?
    (set! failed? #t))
  (format #t "~a ~a~a~%" (if ok? "PASS" "FAIL") name
          (match details
            (() "")
            ((text . arguments)
             (string-append ": " (apply format #f text arguments))))))

(define (start-daemon . arguments)
  "Start a daemon with ARGUMENTS and return its process ID."
  (set! writes '())
  (match (primitive-fork)
    (0 (catch #t
         (lambda ()
           (dup2 (fileno for-daemon) 2)
           (apply execl launcher launcher daemon "--disable-chroot"
                  "--no-substitutes" "--no-offload" arguments))
         (lambda _ (primitive-_exit 127))))
    (pid pid)))

(define (serve)
  "Start a daemon; return its process ID and a connection to it."
  (when (file-exists? socket-name)
    (delete-file socket-name))
  (let ((pid (start-daemon (string-append "--listen=" socket-name))))
    (let loop ((tries 0))
      (take-writes! 10000)
      (match (and (file-exists? socket-name)
                  (false-if-exception (open-connection socket-name)))
        (#f (when (= tries 6000)
              (kill pid SIGKILL)
              (error "the daemon does not accept connections"))
            (loop (+ tries 1)))
        (store (values pid store))))))

(define (end-of pid)
  "Wait for PID to end, taking what it writes; return its status."
  (let loop ((tries 0))
    (take-writes! 1000)
    (match (waitpid pid WNOHANG)
      ((0 . _)
       (when (= tries 30000)
         (kill pid SIGKILL))
       (usleep 1000)
       (loop (+ tries 1)))
      ((_ . status)
       (take-writes! 0)
       status))))

;; Stops which come as the last client leaves: the daemon may end while it
;; still says why it is there.
(let loop ((i 0) (said 0) (cut 0) (bad 0))
  (if (< i 100)
      (call-with-values serve
        (lambda (pid store)
          (close-connection store)
          (kill pid SIGTERM)
          (end-of pid)
          (let ((log (string-concatenate (reverse writes))))
            (loop (+ i 1)
                  (if (string-null? log) said (+ said 1))
                  (if (or (string-null? log) (string-suffix? "\n" log))
                      cut
                      (+ cut 1))
                  (+ bad (broken))))))
      (result (zero? bad) "100 stops as the client leaves"
              "~a said something, ~a logs end inside a line, ~a writes are not whole lines"
              said cut bad)))

;; A client which stays: the daemon has to say why it is still there.
(call-with-values serve
  (lambda (pid store)
    (add-text-to-store store "log-lines" "held")
    (take-writes! 200000)
    (set! writes '())
    (kill pid SIGTERM)
    (select (list from-daemon) '() '() 30)
    (take-writes! 200000)
    (result (match writes
              ((write) (and (whole? write)
                            (string-contains write "caught signal")
                            #t))
              (_ #f))
            "a stop with a connected client" "~a writes, the first ~s"
            (length writes) (first-write))
    (close-connection store)
    (result (eqv? (status:term-sig (end-of pid)) SIGTERM)
            "the daemon ends by the signal")))

;; Two connections which the daemon has something to say about at once: each
;; leaves before it has said a word.
(define (open-two)
  (map (lambda (_)
         (let ((connection (socket PF_UNIX SOCK_STREAM 0)))
           (connect connection AF_UNIX socket-name)
           connection))
       '(1 2)))

(define (await-writes n)
  (let loop ((tries 0))
    (take-writes! 0)
    (when (and (< (length writes) n) (< tries 10000))
      (usleep 1000)
      (loop (+ tries 1)))))

(call-with-values serve
  (lambda (pid store)
    (set! writes '())
    (do ((i 0 (+ i 1)))
        ((= i 100))
      (for-each close-port (open-two))
      (await-writes (* 2 (+ i 1))))
    (take-writes! 200000)
    (let ((reports (count (lambda (write) (string-contains write "end of file"))
                          writes)))
      (result (and (zero? (broken)) (= reports 200))
              "two connections log at the same time"
              "~a reports, ~a writes are not whole lines" reports (broken)))
    (set! writes '())
    (let ((connections (open-two)))
      (usleep 50000)
      (kill pid SIGTERM)
      (for-each close-port connections))
    (take-writes! 200000)
    (close-connection store)
    (end-of pid)
    (result (and (pair? writes) (zero? (broken)))
            "a stop while two connections log"
            "~a writes, ~a are not whole lines" (length writes) (broken))))

;; What nothing in the daemon catches is said by the runtime.
(end-of (start-daemon "--listen=/dev/null/socket"))
(result (match writes
          ((write) (whole? write))
          (_ #f))
        "a start which fails" "~a writes, the first ~s"
        (length writes) (first-write))

(exit (not failed?))
