;; The client of import-interrupted.sh: imports which stop halfway.  After each
;; there is nothing of it in the store and the daemon has as many descriptors
;; open as before.
(use-modules (guix store)
             (rnrs bytevectors)
             (rnrs io ports)
             (ice-9 ftw)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(sigaction SIGPIPE SIG_IGN)

(define (bytes . parts)
  "PARTS, bytevectors, one after the other."
  (call-with-values open-bytevector-output-port
    (lambda (port get)
      (for-each (lambda (part) (put-bytevector port part)) parts)
      (get))))

(define (int n)
  (let ((bv (make-bytevector 8 0)))
    (bytevector-u64-set! bv 0 n (endianness little))
    bv))

(define (str s)
  (let ((data (string->utf8 s)))
    (bytes (int (bytevector-length data)) data
           (make-bytevector (modulo (- (bytevector-length data)) 8) 0))))

(define (words . strings) (apply bytes (map str strings)))

(define (regular contents)
  (bytes (words "(" "type" "regular" "contents") (str contents) (str ")")))

(define (entry name node)
  (bytes (words "entry" "(" "name") (str name) (str "node") node (str ")")))

(define (directory . entries)
  (bytes (words "(" "type" "directory") (apply bytes entries) (str ")")))

;; The start of an export of one item: the number which announces it and the
;; magic string of its archive.
(define start (bytes (int 1) (str "nix-archive-1")))

;; Files and then BOTTOM, three directories down.
(define (deep bottom)
  (directory
   (entry "a" (directory
               (entry "b" (directory
                           (entry "c" (regular (make-string 100000 #\c)))
                           (entry "d" (directory
                                       (entry "e" (regular "e"))
                                       (entry "f" bottom)))))))))

(define (connect) (open-connection (getenv "GUIX_DAEMON_SOCKET")))

(define (left)
  "What of an import is in the store."
  (or (scandir (%store-prefix)
               (lambda (name) (string-suffix? "-import" name)))
      '()))

(define descriptor-directory
  (string-append "/proc/" (getenv "IMPORT_DAEMON_PID") "/fd"))

(define (descriptors)
  "The number of descriptors the daemon has open, or #f where they cannot be
counted."
  (and (file-exists? descriptor-directory)
       (length (scandir descriptor-directory
                        (lambda (name) (not (member name '("." ".."))))))))

(define (settled)
  "The number of descriptors, once it has stayed the same for half a second."
  (let loop ((last (descriptors)) (same 0))
    (usleep 100000)
    (let ((now (descriptors)))
      (cond ((>= same 5) now)
            ((equal? now last) (loop now (+ same 1)))
            (else (loop now 0))))))

(define (eventually done?)
  "Whether DONE? becomes true within ten seconds."
  (let loop ((tries 0))
    (or (done?)
        (and (< tries 200)
             (begin (usleep 50000) (loop (+ tries 1)))))))

(define (import-from port)
  "Import what PORT holds.  Return the daemon's refusal, or #f if there is
none, and close the connection."
  (let ((store (connect)))
    (let ((refusal (guard (c ((store-protocol-error? c)
                              (store-protocol-error-message c)))
                     (import-paths store port)
                     #f)))
      (close-connection store)
      refusal)))

(define (from-bytes data) (open-bytevector-input-port data))

(define bad (bytes start (deep (words "(" "type" "fifo" ")"))))

(define failures 0)

(define (report what ok? . notes)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a import-interrupted: ~a: ~a~%" (if ok? "PASS" "FAIL") what notes))

;; One import which succeeds and one which is refused, so that what the daemon
;; opens once and keeps is open.
(define store (connect))
(define good (add-text-to-store store "good" "good"))
(define export
  (call-with-values open-bytevector-output-port
    (lambda (port get)
      (export-paths store (list good) port #:sign? #f)
      (get))))
(close-connection store)
(import-from (from-bytes export))
(import-from (from-bytes bad))

(define before (settled))
(unless before
  (format #t "SKIP: import-interrupted: descriptors (they cannot be counted here)~%"))

(define (check what refusal expected)
  (let ((gone (eventually (lambda () (null? (left)))))
        (closed (or (not before)
                    (eventually (lambda () (= (descriptors) before))))))
    (report what
            (and gone closed
                 (or (not expected)
                     (and refusal (string-contains refusal expected))))
            refusal
            (if gone "nothing left" (list "left" (left)))
            (if before
                (list "descriptors" (descriptors) "before" before)
                "descriptors not counted"))))

;; An archive which breaks off.  The client cannot say that it has no more: it
;; fails itself when its source ends early, and closes the connection.
(define (cut-short data)
  "Import DATA, which ends in the middle of an item.  Return what of it was in
the store when the source ended, or #f if it never did or the import did not
fail."
  (let* ((source (from-bytes data))
         (held #f)
         (port (make-custom-binary-input-port
                "export"
                (lambda (bv start count)
                  (let ((read (get-bytevector-n! source bv start count)))
                    (cond ((eof-object? read)
                           (set! held (left))
                           0)
                          (else read))))
                #f #f #f))
         (store (connect)))
    (let ((failed (catch #t
                    (lambda () (import-paths store port) #f)
                    (lambda _ #t))))
      (close-connection store)
      (and failed held))))

(define held-at-the-end
  (let* ((whole (bytes start (deep (regular (make-string 100000 #\f)))))
         (part (make-bytevector (- (bytevector-length whole) 50000))))
    (bytevector-copy! whole 0 part 0 (bytevector-length part))
    (cut-short part)))

(if (pair? held-at-the-end)
    (check "an archive which breaks off deep inside a directory" #f #f)
    (report "an archive which breaks off deep inside a directory" #f
            "the daemon held nothing of it when it broke off" held-at-the-end))

(check "an archive which turns bad deep inside a directory"
       (import-from (from-bytes bad)) "unknown NAR node type")

;; A client which goes away when the daemon holds half of a large file.
(define size (* 16 1024 1024))
(define head
  (bytes start
         (words "(" "type" "directory" "entry" "(" "name" "a" "node"
                "(" "type" "directory" "entry" "(" "name" "big" "node"
                "(" "type" "regular" "contents")
         (int size)))
(define zeros (make-bytevector 65536 0))

(define (held)
  "How much of the large file is in the store."
  (apply + 0
         (map (lambda (name)
                (let ((file (string-append (%store-prefix) "/" name
                                           "/unpacked/a/big")))
                  (if (file-exists? file) (stat:size (stat file)) 0)))
              (left))))

(define halfway #f)

(define large
  (let ((position 0))
    (make-custom-binary-input-port
     "export"
     (lambda (bv start count)
       (cond ((< position (bytevector-length head))
              (let ((n (min count (- (bytevector-length head) position))))
                (bytevector-copy! head position bv start n)
                (set! position (+ position n))
                n))
             ((< position (quotient size 2))
              (let ((n (min count (bytevector-length zeros))))
                (bytevector-copy! zeros 0 bv start n)
                (set! position (+ position n))
                n))
             (else
              (set! halfway (held))
              (throw 'client-goes-away))))
     #f #f #f)))

(let ((connection (connect)))
  (catch 'client-goes-away
    (lambda () (import-paths connection large))
    (const #t))
  (close-connection connection))
(if (and halfway (> halfway 0))
    (check "a client which goes away in the middle of a large file" #f #f)
    (report "a client which goes away in the middle of a large file" #f
            "the daemon held nothing of the file when the client went away"))

;; And the daemon still imports.
(report "an import afterwards" (not (import-from (from-bytes export))))

(exit (if (zero? failures) 0 1))
