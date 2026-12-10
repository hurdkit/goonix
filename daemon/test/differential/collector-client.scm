;; H8: one unbounded collection on its own connection.  The harness kills
;; this process mid-collection (disconnect test) or lets it run dry.
(use-modules (guix store) (srfi srfi-11))

(format #t "client-pid=~a~%" (getpid))
(force-output)

(define store (open-connection (getenv "COL_SOCKET")))
(let-values (((deleted freed) (collect-garbage store)))
  (format #t "collector-client: deleted ~a freed ~a~%"
          (length deleted) freed)
  (force-output))
(primitive-exit 0)
