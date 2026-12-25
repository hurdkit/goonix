;; The clients of accept-backlog.sh.
(use-modules (guix store) (guix tests)
             (srfi srfi-1)
             (ice-9 format))

(setvbuf (current-output-port) 'line)
(sigaction SIGPIPE SIG_IGN)

(define socket-file (getenv "GUIX_DAEMON_SOCKET"))
(define daemon
  (call-with-input-file (string-append (getenv "ACCEPT_FIXTURE") "/daemon.pid")
    read))
(define clients 64)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

;; A socket connected to the daemon without waiting for it, or #f when the
;; daemon's queue does not take another one now.
(define (connect-now)
  (let ((port (socket PF_UNIX (logior SOCK_STREAM SOCK_NONBLOCK) 0)))
    ;; `connect' gives #f where it would have to wait.
    (if (false-if-exception (connect port AF_UNIX socket-file))
        (begin
          (fcntl port F_SETFL
                 (logand (fcntl port F_GETFL) (lognot O_NONBLOCK)))
          port)
        (begin
          (close-port port)
          #f))))

(define (served? port)
  (false-if-exception
   (let ((store (open-connection #:port port)))
     (valid-path? store (string-append (%store-prefix)
                                       "/00000000000000000000000000000000-x"))
     #t)))

(kill daemon SIGSTOP)
(define ports
  (let loop ((count 0) (result '()))
    (if (< count clients)
        (loop (+ count 1) (cons (connect-now) result))
        result)))
(kill daemon SIGCONT)

(define connected (filter port? ports))
(format #t "  connected ~a of ~a~%" (length connected) clients)
(expect "every client connects while the daemon is busy"
        (= (length connected) clients))
(expect "every client which connected is served" (every served? connected))
(primitive-_exit (if (zero? failures) 0 1))
