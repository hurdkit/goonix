;; H8 harness watcher: ONE process, ONE connection (opened before the
;; collection starts).  Prints "WATCH connected" once the connection is
;; up -- the harness waits for that line before starting the collecting
;; client -- then polls on that same connection until at least one
;; sampled path (every 37th seeded path) is no longer valid, prints
;; "WATCH started" and exits 0.  The harness bounds the watcher with
;; timeout, so a daemon that blocks even this pre-existing connection
;; fails in a bound instead of hanging the loop.
(use-modules (guix store) (ice-9 rdelim) (srfi srfi-1))

(define socket (getenv "COL_SOCKET"))
(define fixture (getenv "COL_FIXTURE"))

(define paths
  (call-with-input-file (string-append fixture "/seeded-paths")
    (lambda (port)
      (let loop ((acc '()))
        (let ((line (read-line port)))
          (if (eof-object? line) (reverse acc) (loop (cons line acc))))))))

(define sample
  (let loop ((rest paths) (i 0) (acc '()))
    (cond ((null? rest) (reverse acc))
          ((zero? (modulo i 37)) (loop (cdr rest) (+ i 1) (cons (car rest) acc)))
          (else (loop (cdr rest) (+ i 1) acc)))))

(define store (open-connection socket))
(set-build-options store #:use-substitutes? #f)

(format #t "WATCH connected sample=~a/~a~%" (length sample) (length paths))
(force-output)

(let loop ((n 0))
  (let ((remaining (count (lambda (p) (valid-path? store p)) sample)))
    (format #t "WATCH poll=~a remaining=~a~%" n remaining)
    (force-output)
    (cond ((zero? remaining)
           (format #t "WATCH started~%")
           (force-output)
           (primitive-exit 0))
          ((= remaining (length sample))
           (usleep 100000)
           (loop (+ n 1)))
          (else
           (format #t "WATCH started-partial remaining=~a~%" remaining)
           (force-output)
           (primitive-exit 0)))))
