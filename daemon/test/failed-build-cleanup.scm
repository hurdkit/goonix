;; Prepare two real derivations for the failed-build cleanup regression.
(use-modules (guix store) (guix derivations) (srfi srfi-34))
(define fixture (getenv "GOONIX_CLEANUP_FIXTURE"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f #:max-build-jobs 2)
(%graft? #f)
(define cached-bash
  (string-append (getenv "HOME") "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash"))
(define shell (add-to-store store "bash" #t "sha256" cached-bash))
(define ordering (or (getenv "GOONIX_CLEANUP_ORDERING") "controlled"))
(define marker (string-append "goonix-cleanup-sleeper-" (number->string (getpid))))
(call-with-output-file (string-append fixture "/marker")
  (lambda (port) (display marker port)))
(define (script name text)
  (add-text-to-store store (string-append name ".sh") text))
(define (record name drv)
  (call-with-output-file (string-append fixture "/" name ".drv")
    (lambda (port) (display (derivation-file-name drv) port)))
  (call-with-output-file (string-append fixture "/" name ".output")
    (lambda (port) (display (derivation->output-path drv) port))))
(define failing-script
  (script "cleanup-failing"
    (string-append
      "printf '%s\\n' $$ > '" fixture "/failing.pid'\n"
      "printf '%s\\n' \"$NIX_BUILD_TOP\" > '" fixture "/failing.work'\n"
      "printf failed > '" fixture "/failing-started'\n"
      "while ! test -e '" fixture "/sleeper-started'; do\n"
      "  if read -t 1 _ < '" fixture "/tick'; then :; fi\n"
      "done\n"
      "printf exiting > '" fixture "/failing-exiting'\n"
      (if (string=? ordering "immediate")
          (string-append "printf released > '" fixture "/failing-released'\n")
          (string-append
            "read _ < '" fixture "/release-failing'\n"
            "printf released > '" fixture "/failing-released'\n"))
      "exit 1\n")))
(define failing
  (derivation store "cleanup-failing" shell (list "-e" failing-script)
              #:sources (list shell failing-script)))
(record "failing" failing)
(define sleeper-script
  (script "cleanup-sleeper"
    (string-append
      "printf '%s\\n' $$ > '" fixture "/sleeper.pid'\n"
      "printf '%s\\n' \"$NIX_BUILD_TOP\" > '" fixture "/sleeper.work'\n"
      "printf '%s\\n' \"$out\" > '" fixture "/sleeper-output'\n"
      "printf started > '" fixture "/sleeper-started'\n"
      "while ! test -e '" fixture "/release-sleeper'; do\n"
      "  if read -t 1 _ < '" fixture "/tick'; then :; fi\n"
      "done\n"
      "printf done > $out\n")))
(define sleeper
  (derivation store "cleanup-sleeper" shell (list "-e" sleeper-script marker)
              #:sources (list shell sleeper-script)))
(record "sleeper" sleeper)
(format #t "CLEANUP_FIXTURE_READY~%")
(close-connection store)
