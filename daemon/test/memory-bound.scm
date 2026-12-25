;; The client of memory-bound.sh: the registration named by MEMORY_BOUND_CASE.
;; It checks the registered hash and size against the archive of what is in the
;; store, and says what was registered; for an import which is to be refused,
;; that nothing of it is in the store.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix serialization) (guix tests)
             ((guix hash) #:select (file-hash*))
             ((guix base16) #:select (bytevector->base16-string))
             ((gcrypt hash) #:select (sha256))
             (gcrypt pk-crypto)
             ((guix pki) #:select (signature-sexp))
             (gnu packages bootstrap)
             (ice-9 binary-ports)
             (ice-9 ftw)
             (ice-9 textual-ports)
             (rnrs bytevectors)
             (srfi srfi-34)
             (ice-9 format)
             (ice-9 match))

(%graft? #f)

(define case-name (getenv "MEMORY_BOUND_CASE"))
(define input (getenv "MEMORY_BOUND_INPUT"))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define (bootstrap name)
  (add-to-store store name #t "sha256"
                (search-bootstrap-binary name (%current-system))))

;; The output of the shell script TEXT, built with ADDRESSING.
(define (built text addressing)
  (let* ((shell (bootstrap "bash"))
         (mkdir (bootstrap "mkdir"))
         (script (add-text-to-store store "memory-bound.sh" text))
         (drv (derivation store "memory-bound" shell (list "-e" script)
                          #:sources (list shell mkdir script)
                          #:env-vars `(("mkdir" . ,mkdir))
                          #:addressing addressing)))
    (build-derivations store (list drv))
    (realised-output-path store drv "out")))

;; 256 MiB in one file, and in 16 directories of 16 files.
(define one-file "\
s=$(printf '%*s' 1048576 '')
for ((i=0; i<256; i++)); do printf %s \"$s\"; done > \"$out\"
")

(define tree "\
s=$(printf '%*s' 1048576 '')
\"$mkdir\" \"$out\"
for ((d=0; d<16; d++)); do
  \"$mkdir\" \"$out/$d\"
  for ((f=0; f<16; f++)); do printf '%s %s %s' $d $f \"$s\" > \"$out/$d/$f\"; done
done
")

(define (archive-size file)
  (define size 0)
  (define port
    (make-custom-binary-output-port "size"
                                    (lambda (bytes start count)
                                      (set! size (+ size count))
                                      count)
                                    #f #f #f))
  (write-file file port)
  (close-port port)
  size)

;; What was imported into the store and not taken away again.
(define (left-over)
  (or (scandir (%store-prefix)
               (lambda (name) (string-suffix? "-import" name)))
      '()))

;; Write to FILE what `guix archive --export' writes for SOURCE as the item at
;; PATH, with SIGNATURE or without one.
(define (write-export file source path signature)
  (call-with-output-file file
    (lambda (port)
      (write-long-long 1 port)
      (write-file source port)
      (write-int #x4558494e port)
      (write-string path port)
      (write-int 0 port)                          ;no references
      (write-string "" port)                      ;no deriver
      (write-int (if signature 1 0) port)
      (when signature (write-string signature port))
      (write-long-long 0 port))
    #:binary #t))

(define (import-export file)
  (call-with-input-file file
    (lambda (port) (import-paths store port))
    #:binary #t))

;; The path of SOURCE, imported without a signature: that of a plain file added
;; flat, or of a tree added with its archive.
(define (imported source recursive?)
  (let ((path (fixed-output-path "memory-bound"
                                 (file-hash* source #:recursive? recursive?)
                                 #:recursive? recursive?))
        (file (string-append input "/export")))
    (write-export file source path #f)
    (import-export file)
    (unless (null? (left-over))
      (format #t "FAILED ~a: left in the store: ~a~%" case-name (left-over))
      (exit 1))
    path))

;; A signature by the key of the test daemon, over the hash of something else.
(define (signature-of-another)
  (define (key name)
    (string->canonical-sexp
     (call-with-input-file
         (string-append (getenv "GUIX_CONFIGURATION_DIRECTORY") "/" name)
       get-string-all)))
  (let ((public (key "signing-key.pub")))
    (canonical-sexp->string
     (signature-sexp (bytevector->hash-data (sha256 (string->utf8 "another"))
                                            #:key-type (key-type public))
                     (key "signing-key.sec") public))))

(define (refused source)
  ;; A name which nothing of the item gives.
  (let ((path (string-append (%store-prefix) "/" (make-string 32 #\0)
                             "-memory-bound"))
        (file (string-append input "/export")))
    (write-export file source path (signature-of-another))
    (let ((message (guard (c ((store-protocol-error? c)
                              (store-protocol-error-message c)))
                     (import-export file)
                     #f)))
      ;; Refused for the signature, not for a helper which did not run.
      (unless (and message (string-contains message "signed hash")
                   (not (file-exists? path)) (null? (left-over)))
        (format #t "FAILED ~a: ~a, left in the store: ~a~%"
                case-name (or message "not refused") (left-over))
        (exit 1))
      (format #t "REFUSED ~a: ~a~%" case-name message)
      (exit 0))))

(define path
  (match case-name
    ("import-file" (imported (string-append input "/" case-name) #f))
    ("import-tree" (imported (string-append input "/" case-name) #t))
    ("import-refused" (refused (string-append input "/" case-name)))
    ("resolved" (built one-file 'resolved))
    ("ca-file" (built one-file 'content))
    ("ca-tree" (built tree 'content))
    (_ (add-to-store store "memory-bound" #t "sha256"
                     (string-append input "/" case-name)))))

(define info (query-path-info store path))
(define registered
  (let ((hash (path-info-hash info)))
    (if (string? hash) hash (bytevector->base16-string hash))))
(define expected
  (bytevector->base16-string (file-hash* path #:recursive? #t)))
(define size (archive-size path))

(unless (and (string=? registered expected)
             (= size (path-info-nar-size info)))
  (format #t "FAILED ~a: registered ~a of ~a bytes, the store holds ~a of ~a~%"
          case-name registered (path-info-nar-size info) expected size)
  (exit 1))
(format #t "REGISTERED ~a ~a ~a ~a ~a~%" case-name (basename path) registered
        size (map basename (path-info-references info)))
