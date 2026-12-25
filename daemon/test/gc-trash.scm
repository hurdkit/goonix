;; A collection removes what has its trash directory's name as that thing
;; itself, and makes the directory anew, as the C++ daemon does (gc.cc).  What
;; a link there names stays as it is.
(use-modules (guix store) (ice-9 ftw) (ice-9 textual-ports))

(setvbuf (current-output-port) 'line)

(define fixture (getenv "GOONIX_GC_TRASH_FIXTURE"))
(define elsewhere (string-append fixture "/elsewhere"))
(define kept (string-append elsewhere "/kept"))
(define trash (string-append (%store-prefix) "/trash"))

(define (connect)
  (open-connection (getenv "GUIX_DAEMON_SOCKET")))

;; A directory in the store which is not registered, for the collection to
;; move into the trash directory.
(define item
  (string-append (%store-prefix) "/00000000000000000000000000000000-dead"))
(mkdir item)
(call-with-output-file (string-append item "/file")
  (lambda (port) (display "dead" port)))

(mkdir elsewhere)
(call-with-output-file kept (lambda (port) (display "kept" port)))
(symlink elsewhere trash)

(let ((store (connect)))
  (collect-garbage store)
  (close-connection store))

(define failures 0)
(define (check what ok?)
  (unless ok?
    (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(check "the file the link leads to is there"
       (and (file-exists? kept)
            (string=? "kept" (call-with-input-file kept get-string-all))))
(check "nothing else came to the directory the link names"
       (equal? '("." ".." "kept") (scandir elsewhere)))
(check "the dead directory is gone" (not (false-if-exception (lstat item))))
(check "no link is left under the trash directory's name"
       (not (false-if-exception (lstat trash))))

(unless (zero? failures)
  (error "failed cases" failures))
(format #t "trash directory: PASS~%")
