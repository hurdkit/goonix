;; A client of a store is served, and then its links directory is there, or it
;; is refused (links-directory.sh).
(use-modules (guix store) (srfi srfi-34))

(define served?
  (false-if-exception
   (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
     (valid-path? store (string-append (%store-prefix)
                                       "/00000000000000000000000000000000-x"))
     (close-connection store)
     #t)))

(define links (string-append (%store-prefix) "/.links"))

(exit
 (if (string=? (getenv "GOONIX_LINKS_EXPECTED") "served")
     (and served?
          (let ((status (false-if-exception (lstat links))))
            (and status (eq? (stat:type status) 'directory))))
     (not served?)))
