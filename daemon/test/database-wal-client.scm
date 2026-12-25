;; The client side of database-wal-client.sh.  Items are registered in the
;; store database directly, as 'guix offload' does with what it receives.
;;   ask NAME...         a new connection to the daemon finds each item valid
;;   register HOW NAME   HOW is default, wal (as a client before this one
;;                       does) or killed (in WAL mode, without closing)
;;   turn-on NAME        register in WAL mode while a connection is held
(use-modules (guix store)
             (guix store database)
             (guix build store-copy)
             (ice-9 match))

(define (item name)
  (string-append (%store-prefix) "/" (make-string 32 #\a) "-" name))

(define (check condition label)
  (unless condition
    (format (current-error-port) "FAIL ~a~%" label)
    (exit 1)))

(define (ask store name)
  (check (valid-path? store (item name))
         (string-append name " is not valid to the daemon")))

(define (register how name)
  (define path (item name))
  (define (add db)
    (register-items db (list (store-info path #f '()))))
  (call-with-output-file path
    (lambda (port) (display name port)))
  (match how
    ("default" (with-database (store-database-file) db (add db)))
    ("wal" (with-database (store-database-file) db #:wal-mode? #t (add db)))
    ("killed" (with-database (store-database-file) db #:wal-mode? #t
                (add db)
                (kill (getpid) SIGKILL)))))

(match (cdr (command-line))
  (("ask" names ...)
   (let ((store (open-connection)))
     (valid-path? store (item "nothing"))
     (for-each (lambda (name) (ask store name)) names)))
  (("register" how name)
   (register how name))
  (("turn-on" name)
   (let ((held (open-connection)))
     (valid-path? held (item "nothing"))
     (register "wal" name)
     (ask (open-connection) name)
     (ask held name))))
