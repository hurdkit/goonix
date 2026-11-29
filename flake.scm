;; goonix: the goonix flake of goonix itself, beside the Nix flake.
;;
;;   guix shell                     the development shell (shells default)
;;   guix shell .#default -- CMD    one command in it
;;   guix shell .#daemon            the Cabal project of daemon/
;;   guix build .#default           goonix with the Haskell daemon
;;
;; The packages build this tree: its tracked files, as they are in the work
;; tree.  Their recipe is in guix/goonix-package.scm, which other users can
;; call with a tree of their own.
(flake
 (format 1)
 (description "goonix: GNU Guix with a content-addressed store, flakes and a Haskell daemon")
 (inputs)
 (outputs
  (lambda (in)
    (use-modules (guix packages)
                 (guix gexp)
                 (ice-9 match)
                 (guix store)
                 (guix derivations)
                 (guix utils)
                 (guix build-system trivial)
                 (gnu packages bash)
                 (gnu packages base)
                 (gnu packages busybox)
                 (gnu packages commencement)
                 (gnu packages compression)
                 (gnu packages backup)
                 (gnu packages gnupg)
                 (gnu packages golang-crypto)
                 (gnu packages guile)
                 (gnu packages haskell)
                 (gnu packages haskell-apps)
                 (gnu packages haskell-xyz)
                 (gnu packages networking)
                 (gnu packages pkg-config)
                 (gnu packages sqlite)
                 (gnu packages ssh)
                 (gnu packages version-control))

    ;; The recipe, from this tree rather than from the Guix that evaluates
    ;; the flake: that Guix may be another commit of goonix, or have none.
    (define recipe
      (begin
        (primitive-load (self-file in "guix/goonix-package.scm"))
        (resolve-interface '(guix goonix-package))))

    (define goonix-package (module-ref recipe 'goonix-package))
    (define goonix-daemon-package (module-ref recipe 'goonix-daemon-package))

    (define tree (string-trim-right (self-file in "") #\/))
    (define commit (self-revision in))

    (define goonix (goonix-package tree #:commit commit))
    (define goonix-cxx-daemon
      (goonix-package tree #:commit commit #:haskell-daemon? #f))
    (define guix-daemon-hs (goonix-daemon-package tree #:commit commit))

    ;; The two-store tests (tests/guix-ca-two-store.sh) put a static BusyBox
    ;; into their test store as 'sleep': a builder there sees nothing else.
    (define busybox/static
      (package
        (inherit busybox)
        (name "busybox-static")
        (arguments
         (substitute-keyword-arguments (package-arguments busybox)
           ((#:tests? _ #t) #f)
           ((#:phases phases)
            #~(modify-phases #$phases
                (add-after 'configure 'link-statically
                  (lambda _
                    (substitute* ".config"
                      (("# CONFIG_STATIC is not set")
                       "CONFIG_STATIC=y"))))
                ;; bin/busybox alone: the links to its applets (sh, ls,
                ;; cp...) would take the place of Bash and Coreutils in the
                ;; shell's profile.
                (add-after 'install 'keep-only-busybox
                  (lambda _
                    (with-directory-excursion #$output
                      (for-each (lambda (file)
                                  (unless (string=? file "./bin/busybox")
                                    (delete-file file)))
                                (find-files "."))
                      (when (file-exists? "sbin")
                        (delete-file-recursively "sbin")))))))))))

    ;; cabal refuses to run while GHC_PACKAGE_PATH is set, and a profile
    ;; with ghc sets it.  This cabal hands the same package databases to
    ;; the real one as --package-db options; ghc gets them from cabal.
    ;; Unless CABAL_CONFIG says otherwise, it reads a configuration without
    ;; package repositories, as the project needs none.
    (define cabal/profile
      (package
        (inherit cabal-install)
        (name "cabal-install-profile")
        (source #f)
        (build-system trivial-build-system)
        (arguments
         (list
          #:modules '((guix build utils))
          #:builder
          #~(begin
              (use-modules (guix build utils))
              (let ((cabal (string-append #$output "/bin/cabal")))
                (mkdir-p (dirname cabal))
                (call-with-output-file cabal
                  (lambda (port)
                    (format port "#!~a/bin/sh
: \"${CABAL_CONFIG:=~a}\"
export CABAL_CONFIG
databases=
if [ -n \"${GHC_PACKAGE_PATH+set}\" ]; then
    IFS=:
    for database in $GHC_PACKAGE_PATH; do
        [ -n \"$database\" ] && databases=\"$databases --package-db=$database\"
    done
    unset IFS GHC_PACKAGE_PATH
fi
case \"${1-}\" in
    build|test|run|repl|bench|exec|configure|haddock|list-bin|freeze|v2-*)
        command=$1; shift
        exec ~a/bin/cabal \"$command\" $databases \"$@\" ;;
    *)
        exec ~a/bin/cabal \"$@\" ;;
esac~%"
                            #$bash-minimal
                            #$(plain-file "cabal-without-repositories.config"
                                          "-- No package repository: the \
Cabal project of daemon/ takes its dependencies from the installed GHC
-- packages, and cabal-install 3.12 stops when the index of a configured
-- repository was never downloaded.
")
                            #$cabal-install #$cabal-install)))
                (chmod cabal #o555)))))
        (native-inputs '())
        (inputs (list bash-minimal cabal-install))
        (propagated-inputs '())
        (synopsis "cabal for a profile that sets GHC_PACKAGE_PATH")))

    (define (output-file package file)
      ;; The file name FILE of the output of PACKAGE, for a variable of the
      ;; shell: its value is a string, and the profile holds PACKAGE.
      ;; Without grafts: computing them would build PACKAGE here, and a
      ;; static program refers to nothing they could replace.
      (with-store store
        (string-append (derivation->output-path
                        (package-derivation store package (system in)
                                            #:graft? #f))
                       file)))

    (define guile-environment
      ;; Not the Guile paths of the process that runs 'guix shell': a
      ;; Nix-built guix exports its own, and with them the compiled files of
      ;; its Guile, which another Guile cannot load (it aborts) and which
      ;; the bootstrap Guile of the tests must not see.  The search paths
      ;; of the profile come first; /var/empty stands in for an empty
      ;; value, which Guile would take for the current directory.
      '(("GUILE_LOAD_PATH" . "/var/empty")
        ("GUILE_LOAD_COMPILED_PATH" . "/var/empty")))

    (define store-environment
      ;; Guix's ld-wrapper takes the store from NIX_STORE, which a Nix shell
      ;; around 'guix shell' sets to /nix/store: it would then add no
      ;; RUNPATH for the profile's libraries, and the daemon built here
      ;; would not find libgcrypt.
      `(("NIX_STORE" . ,(%store-prefix))))

    (define (development-packages package . more)
      ;; MORE, then the development inputs of PACKAGE, as 'guix shell -D'
      ;; takes them, with one package of each name and output: the first,
      ;; which 'guix shell' would keep too.  Its inputs and its build
      ;; system's give bash-minimal, bzip2 and gzip twice, and 'guix flake
      ;; show' and 'check' make the profile without allowing that.
      (let loop ((inputs (append (map (lambda (package)
                                        (list (package-name package) package))
                                      more)
                                 (package-development-inputs package
                                                             (system in))))
                 (seen '())
                 (result '()))
        (match inputs
          (() (reverse result))
          (((_ (? package? package) . output) . rest)
           (let ((key (list (package-name package)
                            (match output ((output) output) (() "out")))))
             (if (member key seen)
                 (loop rest seen result)
                 (loop rest (cons key seen)
                       (cons (match output
                               ((output) (list package output))
                               (() package))
                             result)))))
          ((_ . rest) (loop rest seen result)))))

    (define goonix-version-check
      ;; What the laptop runs as guix-daemon: the Haskell daemon, with the
      ;; helpers it starts, and a 'guix' that runs.
      (computed-file
       "goonix-haskell-daemon-check"
       (with-imported-modules '((guix build utils))
         #~(begin
             (use-modules (guix build utils) (ice-9 popen) (ice-9 rdelim))
             (define (first-line program . arguments)
               (let* ((port (apply open-pipe* OPEN_READ program arguments))
                      (line (read-line port)))
                 (unless (zero? (status:exit-val (close-pipe port)))
                   (error "failed" program arguments))
                 line))
             (let ((daemon (first-line #$(file-append goonix "/bin/guix-daemon")
                                       "--version"))
                   (guix (first-line #$(file-append goonix "/bin/guix")
                                     "--version")))
               (unless (string=? daemon "guix-daemon (GNU Guix) 0.1.0.0")
                 (error "guix-daemon is not the Haskell daemon" daemon))
               (unless (string-suffix? #$(package-version goonix) guix)
                 (error "guix reports another version" guix))
               (for-each (lambda (file)
                           (unless (file-exists? file)
                             (error "missing" file)))
                         (list #$(file-append goonix "/bin/guix-sandbox")
                               #$(file-append goonix
                                              "/libexec/goonix-ca-scan")))
               (call-with-output-file #$output
                 (lambda (port)
                   (format port "~a~%~a~%" daemon guix))))))))

    `((packages
       (default . ,goonix)
       (goonix . ,goonix)
       (goonix-cxx-daemon . ,goonix-cxx-daemon)
       (guix-daemon-hs . ,guix-daemon-hs))
      (shells
       ;; Everything to build the tree and run its tests:
       ;;   ./bootstrap
       ;;   ./configure --localstatedir=/var --sysconfdir=/etc
       ;;   make && make check
       (default
        . ,(shell
            ;; age and openssh for the build; socat and git are fixtures
            ;; of the root-ci gate (builtin:download, builtin:git-download).
            (packages (development-packages goonix
                                            age openssh socat git
                                            busybox/static))
            (environment
             `(("GOONIX_SLEEP_SOURCE"
                . ,(output-file busybox/static "/bin/busybox"))
               ,@guile-environment
               ,@store-environment))))
       ;; cabal in daemon/: the daemon, the wire proxy, the probes and the
       ;; property suites.
       (daemon
        . ,(shell
            ;; The UTF-8 locales, for GHC and Guile reading UTF-8 sources.
            (packages (list ghc cabal/profile ghc-network
                            libgcrypt sqlite zlib bzip2 libarchive
                            guile-3.0-latest gcc-toolchain pkg-config
                            (libc-utf8-locales-for-target)))
            (environment (append guile-environment store-environment)))))
      (checks
       (haskell-daemon . ,goonix-version-check)
       (guix-daemon-hs . ,guix-daemon-hs))))))
