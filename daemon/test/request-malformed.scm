;; The client side of request-malformed.sh: requests written by hand, as no
;; client of Guix writes them.
(use-modules (guix store)
             ((guix serialization) #:select (read-int read-string))
             (rnrs bytevectors)
             (ice-9 binary-ports)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(sigaction SIGPIPE SIG_IGN)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define stderr-last #x616c7473)
(define stderr-error #x63787470)

;; N as the protocol writes a number.
(define (number n)
  (let ((bytes (make-bytevector 8 0)))
    (bytevector-u64-set! bytes 0 n (endianness little))
    bytes))

;; TEXT as a string of the protocol, with HIGH in the upper half of its length
;; and PADDING in the bytes which fill it up.
(define* (string* text #:key (high 0) (padding 0))
  (let* ((bytes (string->utf8 text))
         (size (bytevector-length bytes))
         (fill (make-bytevector (modulo (- 8 (modulo size 8)) 8) padding)))
    (list (number (+ size (* high (expt 2 32)))) bytes fill)))

;; The archive of a file which holds TEXT; FIRST and TYPE give its first two
;; strings.
(define* (archive text #:key (first (string* "nix-archive-1"))
                  (type (string* "type")))
  (list first (string* "(") type (string* "regular") (string* "contents")
        (string* text) (string* ")")))

(define (add-to-store-request . options)
  (list (number 7) (string* "malformed") (number 1) (number 1)
        (string* "sha256") (apply archive "text" options)))

(define (flatten tree)
  (cond ((null? tree) '())
        ((pair? tree) (append (flatten (car tree)) (flatten (cdr tree))))
        (else (list tree))))

;; Send REQUEST on a connection of its own: `accepted', (refused . MESSAGE) or
;; (gone . KEY).
(define (send request)
  (let* ((store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
         (port (store-connection-socket store)))
    (catch #t
      (lambda ()
        (for-each (lambda (bytes) (put-bytevector port bytes))
                  (flatten request))
        (force-output port)
        (let ((frame (read-int port)))
          (cond ((= frame stderr-last) 'accepted)
                ((= frame stderr-error) (cons 'refused (read-string port)))
                (else (cons 'frame frame)))))
      (lambda (key . args) (cons 'gone key)))))

;; Import the stream PARTS give, on a connection of its own, and answer as
;; `send' does.
(define (import-stream parts)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
        (stream (call-with-values open-bytevector-output-port
                  (lambda (port get)
                    (for-each (lambda (bytes) (put-bytevector port bytes))
                              (flatten parts))
                    (get)))))
    (catch #t
      (lambda ()
        (guard (c ((store-protocol-error? c)
                   (cons 'refused (store-protocol-error-message c))))
          (import-paths store (open-bytevector-input-port stream))
          'accepted))
      (lambda (key . args) (cons 'gone key)))))

(define (report name expected answer)
  (expect name
          (or (if expected
                  (and (pair? answer) (eq? 'refused (car answer))
                       (->bool (string-contains (cdr answer) expected)))
                  (eq? 'accepted answer))
              (begin (format #t "  got ~s~%" answer) #f))))

(define (check name expected request)
  (report name expected (send request)))

;; An unsigned export of one item, whose archive is as OPTIONS say.
(define (check-import name expected . options)
  (report name expected
          (import-stream
           (list (number 1) (apply archive "text" options)
                 (number #x4558494e)
                 (string* (string-append (%store-prefix) "/"
                                         (make-string 32 #\0) "-malformed"))
                 (number 0) (string* "") (number 0) (number 0)))))

;; The requests are well formed but for what each case says.
(check "a well formed archive is taken" #f (add-to-store-request))
;; C++ parseDump says this of anything wrong with the first string.
(define no-archive "input doesn't look like a normalized archive")
(check "the archive's first length" no-archive
       (add-to-store-request #:first (string* "nix-archive-1" #:high 1)))
(check "the archive's first word" no-archive
       (add-to-store-request #:first (string* "nix-archive-2")))
(check "the archive's first padding" no-archive
       (add-to-store-request #:first (string* "nix-archive-1" #:padding 1)))
(check "a length inside the archive" "> 32-bit integers"
       (add-to-store-request #:type (string* "type" #:high 1)))
(check "a well formed string is taken" #f
       (list (number 1) (string* (string-append (%store-prefix) "/x"))))
(check "padding of a string" "non-zero padding"
       (list (number 1)
             (string* (let pad ((path (string-append (%store-prefix) "/x")))
                        ;; A length with bytes to fill.
                        (if (zero? (modulo (string-length path) 8))
                            (pad (string-append path "x"))
                            path))
                      #:padding 1)))

;; An import reaches the same parser.
(check-import "import: a well formed archive is read to the signature"
              "lacks a signature")
(check-import "import: the archive's first length" no-archive
              #:first (string* "nix-archive-1" #:high 1))
(check-import "import: the archive's first word" no-archive
              #:first (string* "nix-archive-2"))
(check-import "import: the archive's first padding" no-archive
              #:first (string* "nix-archive-1" #:padding 1))

(exit (if (zero? failures) 0 1))
