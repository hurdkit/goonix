;; H8 scale probe: time an unbounded collection over a dead chain of
;; 600 paths and then of 2400 paths (each path references the previous).
;; Liveness over a chain is the worst case for the pre-fix collector,
;; which recomputed canReachRoot with a fresh memo for every path:
;; quadratic.  The harness asserts the 2400/600 time ratio stays well
;; below the quadratic factor (16) and prints both times.
(use-modules (guix store) (srfi srfi-1))

(define (now)
  (let ((t (gettimeofday)))
    (+ (car t) (/ (cdr t) 1000000.0))))

(define socket (getenv "COL_SOCKET"))
(define store (open-connection socket))
(set-build-options store #:use-substitutes? #f)

(define (seed-chain prefix n)
  (let loop ((i 0) (prev #f))
    (unless (= i n)
      (loop (+ i 1)
            (add-text-to-store store
                               (string-append prefix "-"
                                              (number->string i))
                               (number->string i)
                               (if prev (list prev) '()))))))

(for-each
 (lambda (n)
   (seed-chain (string-append "col-scale-" (number->string n)) n)
   (let ((t0 (now)))
     (collect-garbage store)
     (format #t "SCALE n=~a secs=~a~%" n (- (now) t0))
     (force-output)))
 (list 600 2400))

(primitive-exit 0)
