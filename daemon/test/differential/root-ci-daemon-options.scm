;; goonix: a build in the chroot of a daemon that root-ci-daemon-options.sh
;; started with the command line of the Guix service.
;;
;; Usage: root-ci-daemon-options.scm
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (rnrs io ports))

(define store (open-connection))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define builder
  (add-text-to-store store "daemon-options-builder.sh"
                     "printf 'built in the chroot\\n' > \"$out\"\n"))

(define drv
  (derivation store "daemon-options" shell (list "-e" builder)
              #:sources (list shell builder)))

(define built
  (catch #t
    (lambda () (build-derivations store (list drv)) #t)
    (lambda args
      (format #t "  ~s~%" args)
      #f)))

(format #t "  the daemon builds: ~a~%" (if built "yes" "NO"))
(format #t "daemon-options: ~a~%" (if built "pass" "FAIL"))
(exit built)
