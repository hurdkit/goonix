;; H8 disconnect check: after the collecting client was killed, a NEW
;; connection must be able to run a bounded collection promptly (the
;; orphaned collection must have stopped and released the GC lock), and
;; the seeded dead paths must mostly still be there (the orphaned
;; collection did not run to completion).
(use-modules (guix store) (ice-9 rdelim) (srfi srfi-1) (srfi srfi-11))

(define (assert condition message)
  (unless condition (error message)))

(define socket (getenv "COL_SOCKET"))
(define fixture (getenv "COL_FIXTURE"))

(define paths
  (call-with-input-file (string-append fixture "/seeded-paths")
    (lambda (port)
      (let loop ((acc '()))
        (let ((line (read-line port)))
          (if (eof-object? line) (reverse acc) (loop (cons line acc))))))))

(define store (open-connection socket))
(set-build-options store #:use-substitutes? #f)

;; min-freed 1: returns as soon as the collection can start and has
;; deleted (and counted) one path's worth.  If the orphaned collection
;; still holds the GC lock, this waits for it -- the harness bounds the
;; wait with a timeout and counts that as the failure it is.
(let-values (((deleted freed) (collect-garbage store 1)))
  (format #t "CHECK bounded-collect returned deleted=~a freed=~a~%"
          (length deleted) freed))

(define sample
  (let loop ((rest paths) (i 0) (acc '()))
    (cond ((null? rest) (reverse acc))
          ((zero? (modulo i 37)) (loop (cdr rest) (+ i 1) (cons (car rest) acc)))
          (else (loop (cdr rest) (+ i 1) acc)))))

(define remaining
  (count (lambda (p) (file-exists? p)) sample))

(format #t "DISCONNECT sample-remaining=~a/~a~%" remaining (length sample))
(assert (>= (* remaining 10) (* (length sample) 9))
        "orphaned collection ran to completion after its client died")
(format #t "collector-disconnect: PASS~%")
(force-output)
(primitive-exit 0)
