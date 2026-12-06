;;; goonix: keep Automake test reports outside command-output capture.

(define-module (goonix test-driver-log)
  #:use-module (srfi srfi-64)
  #:export (install-log-port!))

(define (install-log-port! runner log)
  "Give RUNNER's reporter the log's saved descriptor, not captured stdout."
  (when log
    (let ((original (test-runner-on-test-end runner)))
      (test-runner-on-test-end! runner
        (lambda (runner)
          (let ((copy (duplicate-port log "wl")))
            (dynamic-wind
              (lambda () #t)
              (lambda () (parameterize ((current-output-port copy))
                           (original runner)))
              (lambda () (close-port copy)))))))))
