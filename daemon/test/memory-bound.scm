;; The client of memory-bound.sh: the registration named by MEMORY_BOUND_CASE.
;; It checks the registered hash and size against the archive of what is in the
;; store, and says what was registered.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix serialization) (guix tests)
             ((guix hash) #:select (file-hash*))
             ((guix base16) #:select (bytevector->base16-string))
             (gnu packages bootstrap)
             (ice-9 binary-ports)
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

(define path
  (match case-name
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
