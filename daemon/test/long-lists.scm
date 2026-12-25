;; The client of long-lists.sh: how long listing the live paths of the store
;; takes, listing the dead ones and asking about all of those at once, on the
;; daemon at GUIX_DAEMON_SOCKET.  LIST_PATHS is how many of each the store was
;; given.
(use-modules (guix store) (srfi srfi-1))

(define total (string->number (getenv "LIST_PATHS")))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define-syntax-rule (timed label expression)
  (let* ((begun (get-internal-real-time))
         (value expression))
    (format #t "T ~a ~a~%" label
            (quotient (* 1000 (- (get-internal-real-time) begun))
                      internal-time-units-per-second))
    value))

;; The root and what it refers to are live, and nothing else is.
(define live (timed "live" (live-paths store)))
(define dead (timed "dead" (dead-paths store)))
(define substitutable (timed "asked" (substitutable-paths store dead)))

(unless (and (= (length live) (+ total 1))
             (= (length dead) total)
             (every (lambda (path) (string-suffix? "-dead" path)) dead)
             (null? substitutable))
  (error "wrong lists" (length live) (length dead) (length substitutable)))
(close-connection store)
