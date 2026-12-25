;;; goonix: 'connect*' of (guix ftp-client).

(define-module (test-goonix-connect)
  #:use-module (guix ftp-client)
  #:use-module (srfi srfi-64))

(test-begin "goonix-connect")

(test-equal "connect* with a timeout, connection refused"
  ECONNREFUSED
  ;; A socket which is bound and does not listen keeps its port from others
  ;; and refuses every connection to it.
  (let ((bound  (socket AF_INET SOCK_STREAM 0))
        (client (socket AF_INET SOCK_STREAM 0)))
    (bind bound AF_INET INADDR_LOOPBACK 0)
    (catch 'system-error
      (lambda ()
        (connect* client
                  (make-socket-address AF_INET INADDR_LOOPBACK
                                       (sockaddr:port (getsockname bound)))
                  30)
        'connected)
      (lambda args
        (system-error-errno args)))))

(test-end "goonix-connect")
