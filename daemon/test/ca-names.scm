;; The client of ca-names.sh: one content-addressed build whose output has
;; entries with names which are not ASCII, and what was registered for it.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             ((guix base16) #:select (bytevector->base16-string))
             (gnu packages bootstrap)
             (srfi srfi-34))

(%graft? #f)

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define (bootstrap name)
  (add-to-store store name #t "sha256"
                (search-bootstrap-binary name (%current-system))))

(define shell (bootstrap "bash"))
(define mkdir (bootstrap "mkdir"))

(define script
  (add-text-to-store store "ca-names.sh" "\
\"$mkdir\" \"$out\" \"$out/\"$'d\\303\\251'
printf accented > \"$out/\"$'\\303\\251'
printf 'no text' > \"$out/\"$'\\377'
printf %s \"$out/\"$'d\\303\\251/self' > \"$out/\"$'d\\303\\251/self'
printf %s \"$mkdir\" > \"$out/input\"
"))

(define drv
  (derivation store "ca-names" shell (list "-e" script)
              #:sources (list shell mkdir script)
              #:env-vars `(("mkdir" . ,mkdir))
              #:addressing 'content))

(exit
 (guard (c ((store-protocol-error? c)
            (format #t "FAILED ~a~%" (store-protocol-error-message c))
            #f))
   (build-derivations store (list drv))
   (let* ((path (realised-output-path store drv "out"))
          (info (query-path-info store path))
          (hash (path-info-hash info)))
     (format #t "BUILT ~a~%" path)
     (format #t "REGISTERED ca-names ~a ~a ~a ~a~%" (basename path)
             (if (string? hash) hash (bytevector->base16-string hash))
             (path-info-nar-size info)
             (map basename (path-info-references info))))
   #t))
