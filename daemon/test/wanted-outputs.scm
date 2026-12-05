;; Two dependants may request different outputs of one known derivation.
(use-modules (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (srfi srfi-34))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f
                   #:max-build-jobs 1)
(%graft? #f)
(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))
(define (script name text)
  (add-text-to-store store (string-append name ".sh") text))
(define shared-builder
  (script "wanted-outputs-shared"
    (string-append
      "printf run >> '" (getenv "GOONIX_WANTED_OUTPUTS_FIXTURE") "/runs'\n"
      "printf shared-out > $out\nprintf shared-doc > $doc\n")))
(define shared
  (derivation store "wanted-outputs-shared" shell (list "-e" shared-builder)
              #:outputs '("out" "doc") #:sources (list shell shared-builder)))
;; Realise the first output, then remove only its sibling.  The later request
;; must not mistake an already-handled smaller selection for the whole job.
(build-things store (list (cons (derivation-file-name shared) "out")))
(delete-paths store (list (derivation->output-path shared "doc")))
(unless (and (valid-path? store (derivation->output-path shared "out"))
             (not (valid-path? store (derivation->output-path shared "doc"))))
  (error "failed to construct one-valid-output fixture"))
(define (dependent name output)
  (let ((body (script name (string-append "printf " name " > $out\n"))))
    (derivation store name shell (list "-e" body)
                #:sources (list shell body)
                #:inputs (list (derivation-input shared (list output))))))
(define left (dependent "wanted-outputs-left" "out"))
(define right (dependent "wanted-outputs-right" "doc"))
(build-things store (list (derivation-file-name left)
                          (derivation-file-name right)))
(unless (and (valid-path? store (derivation->output-path shared "doc"))
             (valid-path? store (derivation->output-path left))
             (valid-path? store (derivation->output-path right)))
  (error "request did not realise every wanted output"))
(format #t "daemon widens wanted outputs for a known derivation: PASS~%")
(close-connection store)
