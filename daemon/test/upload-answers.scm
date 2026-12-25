;; The client of upload-answers.sh which asks, every 10 ms, whether a path is
;; valid, until the file STOP_FILE is there, and says how long the longest
;; answer took.  It makes READY_FILE when it starts.
(use-modules (guix store))

(define stop (getenv "STOP_FILE"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(define absent
  (string-append (%store-prefix) "/00000000000000000000000000000000-absent"))

(define (now)
  (let ((time (gettimeofday)))
    (+ (car time) (/ (cdr time) 1000000.0))))

(valid-path? store absent)
(call-with-output-file (getenv "READY_FILE") (const #t))

(let loop ((longest 0) (answers 0))
  (if (file-exists? stop)
      (begin
        (display (string-append
                  "ANSWERS " (number->string answers) " LONGEST_MS "
                  (number->string (inexact->exact (round (* 1000 longest))))))
        (newline))
      (let ((asked (now)))
        (valid-path? store absent)
        (let ((took (- (now) asked)))
          (usleep 10000)
          (loop (max longest took) (+ answers 1))))))
