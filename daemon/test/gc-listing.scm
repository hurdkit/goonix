;; The client of gc-listing.sh: what --list-live and --list-dead say of entries
;; of the store which are not valid items, on the daemon at
;; GUIX_DAEMON_SOCKET.
(use-modules (guix store) (srfi srfi-1))

(define (connect) (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(define (entry name) (string-append (%store-prefix) "/" name))
(define (item name) (entry (string-append (make-string 32 #\0) "-" name)))
(define (check what condition . details)
  (unless condition (apply error what details)))

(for-each (lambda (name)
            (call-with-output-file (item name) (const #t)))
          '("leftover" "held" "held.lock" "stale.lock"))
(mkdir (item "leftover-directory"))
(mkdir (item "held.chroot"))
(call-with-output-file (entry "junk") (const #t))

;; One connection has a temporary root on a path which is not valid yet.
(define holder (connect))
(add-temp-root holder (item "held"))
;; Another added an item and is gone.
(define loose
  (let* ((store (connect))
         (path (add-text-to-store store "loose" "loose")))
    (close-connection store)
    path))

(define store (connect))
(define rooted (add-text-to-store store "rooted" "rooted"))
(symlink rooted (string-append (getenv "GUIX_STATE_DIRECTORY") "/gcroots/rooted"))

;; The daemon drops the roots of a closed connection soon, not at once.
(let loop ((n 0))
  (unless (member loose (dead-paths store))
    (check "an item which nothing keeps is not listed as dead" (< n 100) loose)
    (usleep 100000)
    (loop (+ n 1))))

(define live (live-paths store))
(define dead (dead-paths store))

(for-each (lambda (path)
            (check "a leftover is not listed as dead" (member path dead) path dead))
          (cons (entry "junk")
                (map item '("leftover" "leftover-directory" "stale.lock"))))
(check "an entry with a temporary root is not listed as live"
       (member (item "held") live) live)
(check "an entry with a temporary root is listed as dead"
       (not (member (item "held") dead)) dead)
(for-each (lambda (path)
            (check "a file of a path which is being made is listed"
                   (not (or (member path live) (member path dead))) path))
          (map item '("held.lock" "held.chroot")))
(check "a rooted item is not listed as live only"
       (and (member rooted live) (not (member rooted dead))))
(check "the store's own directories are listed"
       (not (any (lambda (path) (or (member path live) (member path dead)))
                 (list (entry ".links") (entry "trash")))))
(check "a path is listed as live and as dead"
       (null? (lset-intersection string=? live dead)))
(format #t "gc listing: entries which are not valid are listed as C++ lists them: PASS~%")
