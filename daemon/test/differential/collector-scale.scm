;; Scale probe: seed a dead reference chain of 600 paths, collect it
;; while signalling the harness, then the same for 2400 paths.
;; Liveness over a chain is the worst case for the pre-fix collector,
;; which recomputed canReachRoot with a fresh memo for every path:
;; quadratic in CPU work.  The harness measures the daemon tree's CPU
;; time around each collection (via the SCALE-BEGIN/END markers) and
;; gates on the CPU ratio: a collection's own work is its CPU time,
;; while wall time on a shared machine also counts waiting for other
;; load.  Wall times are printed by the harness beside the verdict.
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
   (format #t "SCALE-BEGIN n=~a~%" n)
   (force-output)
   (let ((t0 (now)))
     (collect-garbage store)
     (format #t "SCALE n=~a secs=~a~%" n (- (now) t0))
     (force-output))
   (format #t "SCALE-END n=~a~%" n)
   (force-output))
 (list 600 2400))

(primitive-exit 0)
