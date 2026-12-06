;; Reproduce the system/profile/hooks graph with one substitution-only input.
(use-modules (guix) (guix store) (guix derivations) (guix tests)
             (guix base32) (guix serialization) (gnu packages bootstrap)
             (gcrypt hash) (ice-9 textual-ports) (srfi srfi-34))
(define fixture (getenv "GOONIX_WANTED_OUTPUTS_FIXTURE"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #t #:offload? #f
                   #:substitute-urls (%test-substitute-urls)
                   #:max-build-jobs 2)
(%graft? #f)
(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))
(define (script name text)
  (add-text-to-store store (string-append name ".sh") text))
(define (append-input path)
  (string-append "while IFS= read -r line || test -n \"$line\"; do\n"
                 "  printf '%s\\n' \"$line\" >> $out\n"
                 "done < '" path "'\n"))
(define (derivation-with name text inputs)
  (let ((body (script name text)))
    (derivation store name shell (list "-e" body)
                #:sources (list shell body) #:inputs inputs)))
(define (publish-output-substitute output contents name)
  (let* ((dir (%substitute-directory))
         (payload (string-append dir "/" name ".out"))
         (archive (string-append dir "/" name ".nar")))
    (call-with-output-file payload (lambda (port) (display contents port)))
    (call-with-output-file archive
      (lambda (port) (write-file payload port)))
    (call-with-output-file
        (string-append dir "/nix-cache-info")
      (lambda (port) (format port "StoreDir: ~a\nWantMassQuery: 0\n" (%store-prefix))))
    (call-with-output-file
        (string-append dir "/" (store-path-hash-part output) ".narinfo")
      (lambda (port)
        (format port "StorePath: ~a\nURL: ~a.nar\nCompression: none\nNarSize: 1234\nNarHash: sha256:~a\nReferences: \nSystem: ~a\nDeriver: ~a\n"
                output name
                (bytevector->nix-base32-string (file-sha256 archive))
                (%current-system)
                (basename (derivation-file-name shared)))))))
;; X cannot be built locally. Both outputs must arrive from the substituter.
(define missing-builder (script "wanted-outputs-missing-builder" "missing\n"))
(define shared
  (derivation store "wanted-outputs-shared"
              (string-append missing-builder "/no-such-builder") '()
              #:outputs '("out" "bin")))
(define (hook name outputs)
  (derivation-with (string-append "wanted-outputs-" name)
                   (apply string-append
                          (string-append "printf " name " > $out\n")
                          (map (lambda (output)
                                 (append-input (derivation->output-path shared output)))
                               outputs))
                   (list (derivation-input shared outputs))))
(define (plain name inputs)
  (derivation-with (string-append "wanted-outputs-" name)
                   (string-append "printf " name " > $out\n") inputs))
;; The bin+out hook sits behind a bounded slow input and another real build.
(define delay
  (derivation-with "wanted-outputs-slow-input"
                   (string-append
                     "printf started > '" fixture "/slow-input-started'\n"
                     "n=0\nwhile test $n -lt 80; do\n"
                     "  if read -t 1 _ < '" fixture "/tick'; then :; fi\n"
                     "  n=$((n + 1))\n"
                     "done\n"
                     "printf slow > $out\n") '()))
(define schemas (hook "glib-schemas" '("bin" "out")))
(define icons (hook "gtk-icon-themes" '("out")))
(define modules (hook "gtk-im-modules" '("out")))
(define fonts (hook "fonts-dir" '("out")))
(define pixbuf (hook "gdk-pixbuf-loaders-cache-file" '("out")))
;; A chain delays discovery of the bin+out hook until the other hook jobs and
;; profile's direct X!out need have been discovered.
(define delayed
  (plain "schemas-delayed" (list (derivation-input delay)
                                 (derivation-input schemas))))
(define profile
  (derivation-with "wanted-outputs-profile"
                   (string-append "printf profile > $out\n"
                                  (append-input (derivation->output-path shared "out")))
                   (cons (derivation-input shared '("out"))
                         (cons (derivation-input delayed)
                               (map derivation-input
                                    (list icons modules fonts pixbuf))))))
(define unchecked (plain "shepherd-unchecked" '()))
(define shepherd (plain "shepherd" (list (derivation-input unchecked))))
(define boot (plain "boot" (list (derivation-input shepherd))))
(define system (plain "system"
                      (list (derivation-input boot)
                            (derivation-input profile)
                            (derivation-input shepherd))))
(define (independent name)
  (plain name '()))
(define roots
  (map (lambda (name) (derivation-file-name (independent name)))
       '("niri-session" "greetd-session" "tuigreet" "config" "term-tty")))
(publish-output-substitute (derivation->output-path shared)
                           "substituted shared out\n" "out")
(publish-output-substitute (derivation->output-path shared "bin")
                           "substituted shared bin\n" "bin")
(call-with-output-file (string-append (%substitute-directory) "/bin-output")
  (lambda (port) (display (store-path-hash-part (derivation->output-path shared "bin")) port)))
;; One top-level request, with the same graph roles as the ten-drv request.
(when (equal? (getenv "GOONIX_WANTED_OUTPUTS_PHASE") "request")
  (let ((url (string-append "http://127.0.0.1:"
                            (call-with-input-file
                                (string-append (%substitute-directory) "/port")
                              get-string-all))))
    (set-build-options store #:use-substitutes? #t #:offload? #f
                       #:substitute-urls (list url) #:max-build-jobs 2)
    (build-things store (cons (derivation-file-name system) roots))))
(when (equal? (getenv "GOONIX_WANTED_OUTPUTS_PHASE") "setup")
  (format #t "fixture-ready~%")
  (close-connection store)
  (exit 0))
(unless (and (valid-path? store (derivation->output-path shared "out"))
             (valid-path? store (derivation->output-path shared "bin"))
             (valid-path? store (derivation->output-path schemas))
             (valid-path? store (derivation->output-path icons))
             (valid-path? store (derivation->output-path modules))
             (valid-path? store (derivation->output-path fonts))
             (valid-path? store (derivation->output-path pixbuf))
             (valid-path? store (derivation->output-path profile))
             (valid-path? store (derivation->output-path system)))
  (error "request did not realise every wanted output"))
(format #t "daemon widens wanted outputs for a known derivation: PASS~%")
(close-connection store)
