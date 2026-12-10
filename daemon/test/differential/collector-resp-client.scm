;; H8 responsiveness probe: on a NEW connection, time valid-path? and
;; add-text-to-store while a collection runs on another connection.
;; "still-collecting" = at least one sampled path (every 37th seeded
;; path, read from seeded-paths) is still valid afterwards, i.e. the
;; answers came back DURING the collection rather than after it.
(use-modules (guix store) (ice-9 rdelim) (srfi srfi-1))

(define (now)
  (let ((t (gettimeofday)))
    (+ (car t) (/ (cdr t) 1000000.0))))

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

(define t0 (now))
(define any-valid (any (lambda (p) (valid-path? store p)) sample))
(define t1 (now))
(define added (add-text-to-store store "col-resp-added"
                                 "added during the collection"))
(define t2 (now))
(define still (and any-valid
                   (any (lambda (p) (valid-path? store p)) sample)))

(format #t "RESP valid-path-secs=~a add-text-secs=~a still-collecting=~a added=~a~%"
        (- t1 t0) (- t2 t1) still (basename added))
(force-output)
(primitive-exit 0)
