;; A collection keeps what running processes use, and does not run when the
;; daemon cannot learn what that is.  Both daemons must pass.  Each failed case
;; is printed, and the script fails at the end if there is any.
(use-modules (guix store) (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define work (getenv "BUSY_WORK"))
(define store-directory (getenv "NIX_STORE_DIR"))

;; PROC's result on a connection of its own, or the daemon's error message.
(define (on-store proc)
  (let* ((store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
         (result (guard (c ((store-protocol-error? c)
                            (store-protocol-error-message c)))
                   (proc store))))
    (false-if-exception (close-connection store))
    result))

;; Each item is added on a connection that is closed after: no temporary root
;; is left.
(define* (text name #:optional (references '()))
  (on-store (lambda (store) (add-text-to-store store name name references))))
(define referenced (text "busy-reference"))
(define busy (text "busy-text" (list referenced)))
(define tree (on-store (lambda (store)
                         (add-to-store store "busy-tree" #t "sha256"
                                       (string-append work "/tree")))))
(define unused (text "unused"))
;; The workers of those connections are gone, and their temporary roots with
;; them, before anything is listed.
(sleep 1)

;; Not the test's daemon: stop before anything is collected.
(unless (and (string=? (dirname store-directory) (dirname work))
             (string-prefix? (string-append store-directory "/") unused))
  (error "not the test's own store" store-directory unused))

(define failures 0)
(define (check what pass? got)
  (unless pass?
    (set! failures (+ failures 1))
    (format #t "FAIL ~a: ~s~%" what got)))

;; What the stand-in program prints and ends with from now on.
(define (say status . lines)
  (call-with-output-file (string-append work "/busy")
    (lambda (port)
      (for-each (lambda (line) (display line port) (newline port)) lines)))
  (call-with-output-file (string-append work "/status")
    (lambda (port) (display status port))))

;; An item, a file inside one, and lines that name no item.
(define in-use
  (list busy (string-append tree "/file") "/etc/passwd" "no path" ""
        (string-append store-directory
                       "/00000000000000000000000000000000-missing")))
(define kept (list busy referenced tree))

(define (collect)
  (on-store (lambda (store)
              (call-with-values (lambda () (collect-garbage store))
                (lambda (deleted freed) deleted)))))
(define (refused? result text)
  (and (string? result) (string-contains result text) #t))
(define (intact? item)
  (and (file-exists? item)
       (eq? #t (on-store (lambda (store) (valid-path? store item))))))

(apply say 0 in-use)
(let ((dead (on-store dead-paths)))
  (check "dead paths are listed" (list? dead) dead)
  (when (list? dead)
    (check "an unused item is dead" (member unused dead) dead)
    (for-each (lambda (item)
                (check "an item in use is not dead" (not (member item dead)) item))
              kept)))
(let ((live (on-store live-paths)))
  (for-each (lambda (item)
              (check "an item in use is live"
                     (and (list? live) (member item live)) item))
            kept))
(for-each (lambda (item)
            (let ((result (on-store (lambda (store)
                                      (delete-paths store (list item))))))
              (check "an item in use is not deleted by name"
                     (refused? result "still alive") result)
              (check "it is intact" (intact? item) item)))
          kept)

;; The program fails: nothing is listed, nothing is collected.
(apply say 1 in-use)
(let ((dead (on-store dead-paths)))
  (check "no list of dead paths without the program"
         (refused? dead "failed with exit code 1") dead))
(let ((result (collect)))
  (check "no collection without the program"
         (refused? result "failed with exit code 1") result))
(let ((result (on-store (lambda (store) (delete-paths store (list unused))))))
  (check "nothing is deleted by name without the program"
         (refused? result "failed with exit code 1") result))
(check "the unused item is still there" (intact? unused) unused)

(apply say 0 in-use)
(let ((deleted (collect)))
  (check "the collection runs" (and (list? deleted) (member unused deleted))
         deleted))
(check "the unused item is gone" (not (file-exists? unused)) unused)
(for-each (lambda (item)
            (check "an item in use outlives the collection" (intact? item) item))
          kept)

(format #t "collector-busy: ~a failed~%" failures)
(when (zero? failures)
  (display "collector-busy: PASS\n"))
(exit (if (zero? failures) 0 1))
