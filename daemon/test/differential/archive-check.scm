;; goonix: focused HS-3 archive checks, independent of store deletion.
(use-modules (guix store)
             (guix tests)
             (guix build utils)
             ((guix serialization) #:hide (store-path read-string))
             ((gcrypt hash) #:prefix gcrypt:)
             (srfi srfi-1)
             (srfi srfi-34)
             (srfi srfi-64)
             (ice-9 ftw)
             (rnrs io ports)
             (rnrs bytevectors)
             (ice-9 textual-ports))

;; The runner is there before the group is begun, which it then holds.
(define runner (test-runner-simple))
(test-runner-current runner)
(test-begin "hs3-archive")

(define root (getenv "HS3_ROOT"))
(define source (open-connection))
(define file (add-text-to-store source "signed.txt" "signed payload\n" '()))
(define dump
  (call-with-bytevector-output-port
   (lambda (port) (export-paths source (list file) port #:sign? #t))))
(close-connection source)

(define (with-fresh-store procedure)
  (let* ((name (format #f "~a/~a" root (random-text)))
         (store (string-append name "/store")))
    (mkdir name)
    (mkdir store)
    (dynamic-wind
      (lambda ()
        (setenv "NIX_STORE_DIR" store)
        (setenv "GUIX_DATABASE_DIRECTORY" (string-append name "/db"))
        (setenv "GUIX_STATE_DIRECTORY" (string-append name "/var"))
        (setenv "GUIX_DAEMON_SOCKET" (string-append name "/socket")))
      (lambda () (open-connection))
      (lambda ()
        (setenv "NIX_STORE_DIR" (string-append root "/store"))
        (setenv "GUIX_DATABASE_DIRECTORY" (string-append root "/db"))
        (setenv "GUIX_STATE_DIRECTORY" (string-append root "/var"))
        (setenv "GUIX_DAEMON_SOCKET" (string-append root "/var/socket"))))))

;; Test each archive against a different fresh store.  %store-prefix is
;; initialized when a connection opens, so the archive path is valid there.
(test-assert "signed archive restores into fresh store"
  (let* ((connection (with-fresh-store #f))
         (content "content addressed payload")
         (destination (store-path "text" (gcrypt:sha256 (string->utf8 content))
                                  "restored"))
         (archive
          (call-with-bytevector-output-port
           (lambda (port)
             (write-int 1 port)
             (write-file-tree #t port
                              #:file-type+size
                              (lambda (_) (values 'regular (string-length content)))
                              #:file-port (lambda (_) (open-input-string content)))
             (write-int #x4558494e port)
             (write-string destination port)
             (write-string-list '() port)
             (write-string "" port)
             (write-int 0 port)
             (write-int 0 port)))))
    (and (equal? (import-paths connection (open-bytevector-input-port archive))
                 (list destination))
         (valid-path? connection destination)
         (string=? (call-with-input-file destination get-string-all) content))))

(define (bytevector-prefix bytes length)
  (let ((result (make-bytevector length)))
    (bytevector-copy! bytes 0 result 0 length)
    result))

;; A short archive: the request is written by hand, so that the daemon gets
;; every byte there is and then sees the connection end.  Guix's own client
;; fails on its own account when the port it imports from ends early, and so
;; says nothing of the daemon.

(define %stderr-next #x6f6c6d67)
(define %stderr-read #x64617461)

;; Ask the daemon to import BYTES, and end the connection once it asks for
;; more than that.  Return once the daemon has closed its side.
(define (import-and-hang-up bytes)
  (let* ((store (open-connection))
         (socket (store-connection-socket store)))
    (write-int 27 socket)                          ;import-paths
    (force-output socket)
    (let loop ((start 0))
      (let ((code (read-int socket)))
        (cond ((= code %stderr-read)
               (let ((count (min (read-int socket)
                                 (- (bytevector-length bytes) start))))
                 (unless (zero? count)
                   (let ((chunk (make-bytevector count)))
                     (bytevector-copy! bytes start chunk 0 count)
                     (write-bytevector chunk socket)
                     (force-output socket)
                     (loop (+ start count))))))
              ((= code %stderr-next)
               ((@ (guix serialization) read-string) socket)
               (loop start))
              (else
               (error "the daemon did not ask for the whole archive" code)))))
    (shutdown socket 1)
    (get-bytevector-all socket)
    (close-port socket)))

;; The archive of one file, DESTINATION, holding CONTENT.
(define (archive-of destination content)
  (call-with-bytevector-output-port
   (lambda (port)
     (write-int 1 port)
     (write-file-tree #t port
                      #:file-type+size
                      (lambda (_) (values 'regular (string-length content)))
                      #:file-port (lambda (_) (open-input-string content)))
     (write-int #x4558494e port)
     (write-string destination port)
     (write-string-list '() port)
     (write-string "" port)
     (write-int 0 port)
     (write-int 0 port))))

(define (entries directory)
  (scandir directory
           (lambda (name) (not (member name '("." ".." ".links"))))))

;; Whether DIRECTORY comes to hold BEFORE and nothing else again.
(define (left-as-before? directory before)
  (let wait ((tries 100))
    (or (equal? (entries directory) before)
        (if (zero? tries)
            (begin (format #t "left in ~a: ~s~%" directory (entries directory))
                   #f)
            (begin (usleep 100000) (wait (- tries 1)))))))

(test-assert "a short archive imports nothing and leaves nothing behind"
  (let* ((content (make-string 200000 #\x))
         (destination (store-path "text"
                                  (gcrypt:sha256 (string->utf8 content))
                                  "short"))
         (archive (archive-of destination content))
         (size (bytevector-length archive))
         (temporary (string-append root "/tmp"))
         (stored (entries (%store-prefix)))
         (temporaries (entries temporary)))
    ;; In the middle of the file, and in what follows the files.
    (every (lambda (length)
             (import-and-hang-up (bytevector-prefix archive length))
             (let ((again (open-connection)))
               (and (not (valid-path? again destination))
                    (valid-path? again file)
                    (left-as-before? (%store-prefix) stored)
                    (left-as-before? temporary temporaries))))
           (list (quotient size 2) (- size 40)))))

(test-assert "invalid store path is rejected before authentication"
  (let* ((connection (with-fresh-store #f))
         (text (add-text-to-store connection "x" "x" '()))
         (invalid (string-append (%store-prefix) "/../../notinstore"))
         (payload (string->utf8 "payload"))
         (archive
          (call-with-bytevector-output-port
           (lambda (port)
             (write-int 1 port)
             (write-file-tree #t port
                              #:file-type+size (lambda (_) (values 'regular (bytevector-length payload)))
                              #:file-port (lambda (_) (open-bytevector-input-port payload)))
             (write-int #x4558494e port)
             (write-string invalid port)
             (write-string-list '() port)
             (write-string "" port)
             (write-int 0 port)
             (write-int 0 port)))))
    (guard (condition ((store-protocol-error? condition) #t))
      (import-paths connection (open-bytevector-input-port archive))
      #f)))

(test-end)
(exit (if (zero? (test-runner-fail-count runner)) 0 1))
