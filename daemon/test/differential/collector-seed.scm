;; H8: seed COL_SEED_N flat dead paths (unique small contents, so no
;; deduplication) and write their paths to $COL_FIXTURE/seeded-paths.
(use-modules (guix store) (srfi srfi-1))

(define socket (getenv "COL_SOCKET"))
(define fixture (getenv "COL_FIXTURE"))
(define n (string->number (or (getenv "COL_SEED_N") "30000")))

(define store (open-connection socket))
(set-build-options store #:use-substitutes? #f)

(define paths
  (map (lambda (i)
         (add-text-to-store store
                            (string-append "col-inuse-dead-"
                                           (number->string i))
                            (number->string i)))
       (iota n)))

(call-with-output-file (string-append fixture "/seeded-paths")
  (lambda (port)
    (for-each (lambda (p) (display p port) (newline port)) paths)))
(format #t "collector-seed: ~a paths~%" n)
(force-output)
(primitive-exit 0)
