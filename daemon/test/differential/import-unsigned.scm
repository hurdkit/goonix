;; An archive without a signature is imported only if the store path it names
;; follows from what it holds.  The C++ daemon is the reference and both
;; daemons must pass.  Each case is printed; the script fails at the end if one
;; of them failed.
(use-modules (guix store)
             (gcrypt hash)
             (rnrs bytevectors) (rnrs io ports)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
;; A daemon that ends the connection is one of the ways to refuse.
(sigaction SIGPIPE SIG_IGN)

(define make-store-path (@@ (guix store) make-store-path))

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
  "S as the protocol and archives write a string."
  (let ((data (string->utf8 s)))
    (bytes (int (bytevector-length data))
           data
           (make-bytevector (modulo (- (bytevector-length data)) 8) 0))))

(define* (regular contents #:key executable?)
  (bytes (str "(") (str "type") (str "regular")
         (if executable? (bytes (str "executable") (str "")) (make-bytevector 0))
         (str "contents") (str contents)
         (str ")")))

(define (archive node)
  (bytes (str "nix-archive-1") node))

(define (text-path name contents)
  (make-store-path "text" (sha256 (string->utf8 contents)) name))
(define (flat-path name contents)
  (fixed-output-path name (sha256 (string->utf8 contents)) #:recursive? #f))
(define (recursive-path name nar)
  (fixed-output-path name (sha256 nar) #:recursive? #t))

;; What `guix archive --export' writes for one item, without a signature: no
;; references, no deriver.
(define (export-stream path nar)
  (bytes (int 1) nar (int #x4558494e) (str path) (int 0) (str "") (int 0)
         (int 0)))

(define (connect)
  (open-connection (getenv "GUIX_DAEMON_SOCKET")))

(define (import! data)
  "Return the symbol `accepted', or what the daemon refused DATA with."
  (let ((store (connect)))
    (let ((result (guard (c ((store-protocol-error? c)
                             (store-protocol-error-message c))
                            (else (format #f "the connection broke: ~s" c)))
                    (import-paths store (open-bytevector-input-port data))
                    'accepted)))
      (false-if-exception (close-connection store))
      result)))

(define (valid? path)
  (let* ((store (connect))
         (result (valid-path? store path)))
    (close-connection store)
    result))

(define failures 0)

(define (report what ok? result)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a: ~a~%" (if ok? "PASS" "FAIL") what result))

(define (accepted what path nar)
  (let ((result (import! (export-stream path nar))))
    (report (string-append what " is imported")
            (and (eq? result 'accepted) (valid? path))
            result)))

(define (refused what path nar message)
  (let ((result (import! (export-stream path nar))))
    (report (string-append what " is refused")
            (and (string? result)
                 (string-contains result message)
                 (not (valid? path)))
            result)))

;;; A text item and a flat fixed-output item are plain files; the path says
;;; nothing about an executable bit, so there must be none.

(define unsigned "lacks a signature")

(accepted "a text item" (text-path "text-plain" "probe")
          (archive (regular "probe")))
(refused "a text item marked executable" (text-path "text-executable" "probe")
         (archive (regular "probe" #:executable? #t)) unsigned)
(accepted "a flat item" (flat-path "flat-plain" "probe")
          (archive (regular "probe")))
(refused "a flat item marked executable" (flat-path "flat-executable" "probe")
         (archive (regular "probe" #:executable? #t)) unsigned)

;; The hash of a recursive item is over the archive, the marker included.
(let ((nar (archive (regular "probe" #:executable? #t))))
  (accepted "an executable recursive item"
            (recursive-path "recursive-executable" nar) nar))

(format #t "~a failures~%" failures)
(exit (if (zero? failures) 0 1))
