;; The client side of optimise-roots.sh: delete a path while the session which
;; optimised the store is still there.
(use-modules (guix store)
             (ice-9 format)
             (ice-9 ftw)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define (connect)
  (open-connection (getenv "GUIX_DAEMON_SOCKET")))

;; A session's temporary roots are in a file, which goes with the session.
(define (no-session-left)
  (let ((directory (string-append (getenv "GUIX_STATE_DIRECTORY")
                                  "/temproots")))
    (let loop ((tries 100))
      (and (pair? (scandir directory
                           (lambda (name) (not (member name '("." ".."))))))
           (> tries 0)
           (begin (usleep 100000) (loop (- tries 1)))))))

(define (deletable? store path)
  (guard (c ((store-protocol-error? c) #f))
    (delete-paths store (list path))
    (not (file-exists? path))))

(define item
  (let* ((store (connect))
         (path (add-text-to-store store "optimise-roots" "held")))
    (close-connection store)
    path))
(no-session-left)

(define optimiser (connect))
(optimize-store optimiser)
(let ((other (connect)))
  (expect "held while the optimising session lasts"
          (not (deletable? other item)))
  (close-connection other))
(close-connection optimiser)
(no-session-left)
(let ((other (connect)))
  (expect "free once it has gone" (deletable? other item))
  (close-connection other))

(exit (if (zero? failures) 0 1))
