;; Which links keep what: see collector-roots.sh.  Both daemons must pass.  Each
;; failed case is printed, and the script fails at the end if there is any.
(use-modules (guix store) (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define work (getenv "ROOTS_WORK"))
(define store-directory (getenv "NIX_STORE_DIR"))
(define state (getenv "GUIX_STATE_DIRECTORY"))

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
(define (text name)
  (on-store (lambda (store) (add-text-to-store store name name))))
(define (tree name)
  (on-store (lambda (store)
              (add-to-store store name #t "sha256"
                            (string-append work "/tree")))))
(define direct (text "root-direct"))
(define inner (tree "root-inner"))
(define indirect (tree "root-indirect"))
(define profile (text "root-profile"))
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

(define (root name) (string-append state "/gcroots/" name))
(define (profile-root name) (string-append state "/profiles/" name))
(define (scratch name) (string-append work "/" name))

;; The roots: to an item, to a file inside one, through a second link to a
;; file inside one, and one among the profiles.
(symlink direct (root "direct"))
(symlink (string-append inner "/file") (root "inner"))
(symlink (string-append indirect "/file") (scratch "second"))
(symlink (scratch "second") (root "indirect"))
(symlink profile (profile-root "profile"))

;; Entries that keep nothing, beside them: through a regular file, a link to
;; itself, a target that is gone, and a directory that can be listed but not
;; entered.
(call-with-output-file (scratch "plain") (const #t))
(symlink (scratch "plain/below") (root "through-a-file"))
(symlink (scratch "plain/below") (profile-root "through-a-file"))
(symlink (scratch "loop") (scratch "loop"))
(symlink (scratch "loop") (root "loop"))
(symlink (scratch "gone") (root "gone"))
(mkdir (root "closed"))
(symlink direct (root "closed/entry"))
(chmod (root "closed") #o444)

(define kept (list direct inner indirect profile))
(define (refused? result text)
  (and (string? result) (string-contains result text) #t))
(define (intact? item)
  (and (file-exists? item)
       (eq? #t (on-store (lambda (store) (valid-path? store item))))))
(define (collect)
  (on-store (lambda (store)
              (call-with-values (lambda () (collect-garbage store))
                (lambda (deleted freed) deleted)))))

(let ((dead (on-store dead-paths)))
  (check "dead paths are listed" (list? dead) dead)
  (when (list? dead)
    (check "an item without a root is dead" (member unused dead) dead)
    (for-each (lambda (item)
                (check "a rooted item is not dead" (not (member item dead)) item))
              kept)))
(for-each (lambda (item)
            (let ((result (on-store (lambda (store)
                                      (delete-paths store (list item))))))
              (check "a rooted item is not deleted by name"
                     (refused? result "still alive") result)))
          kept)
(let ((deleted (collect)))
  (check "the collection runs" (and (list? deleted) (member unused deleted))
         deleted))
(for-each (lambda (item)
            (check "a rooted item outlives the collection" (intact? item) item))
          kept)

;; A client's temporary root counts before its path is there: deleting that
;; path by name is refused.
(let ((holder (open-connection (getenv "GUIX_DAEMON_SOCKET")))
      (pending (string-append store-directory "/" (make-string 32 #\0) "-pending")))
  (add-temp-root holder pending)
  (let ((result (on-store (lambda (store) (delete-paths store (list pending))))))
    (check "a path that a client holds is not deleted by name"
           (refused? result "still alive") result))
  (close-connection holder))

;; A link that cannot be followed for another reason: no list, no collection.
(define late (text "unused-later"))
(symlink (scratch "loop/below") (root "beyond-a-loop"))
(let ((dead (on-store dead-paths)))
  (check "no list of dead paths with an unreadable root"
         (refused? dead "symbolic link") dead))
(let ((result (collect)))
  (check "no collection with an unreadable root"
         (refused? result "symbolic link") result))
(check "nothing was deleted" (intact? late) late)
(chmod (root "closed") #o755)

(format #t "collector-roots: ~a failed~%" failures)
(when (zero? failures)
  (display "collector-roots: PASS\n"))
(exit (if (zero? failures) 0 1))
