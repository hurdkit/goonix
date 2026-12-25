;; The client side of schema-version.sh: connect and ask one thing.  The
;; argument is the text of the refusal to expect, or "" when the daemon is to
;; serve.
(use-modules (guix store)
             (srfi srfi-34))

(define expected (cadr (command-line)))

(define answer
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
      (valid-path? store (string-append
                          (%store-prefix)
                          "/00000000000000000000000000000000-none"))
      "")))

(unless (if (string-null? expected)
            (string-null? answer)
            (->bool (string-contains answer expected)))
  (format (current-error-port) "expected ~s, got ~s~%" expected answer)
  (exit 1))
