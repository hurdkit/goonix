;;; goonix: goonix as a package, built from a goonix tree.
;;;
;;; This file is part of GNU Guix.
;;;
;;; GNU Guix is free software; you can redistribute it and/or modify it
;;; under the terms of the GNU General Public License as published by
;;; the Free Software Foundation; either version 3 of the License, or (at
;;; your option) any later version.
;;;
;;; GNU Guix is distributed in the hope that it will be useful, but
;;; WITHOUT ANY WARRANTY; without even the implied warranty of
;;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;;; GNU General Public License for more details.
;;;
;;; You should have received a copy of the GNU General Public License
;;; along with GNU Guix.  If not, see <http://www.gnu.org/licenses/>.

(define-module (guix goonix-package)
  #:use-module (guix packages)
  #:use-module (guix gexp)
  #:use-module (guix monads)
  #:use-module ((guix store) #:select (%store-monad direct-store-path?))
  #:use-module (guix utils)
  #:use-module (ice-9 match)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (goonix-package
            goonix-daemon-package))

;;; Commentary:
;;;
;;; The 'guix' package of the Guix in use builds an upstream commit.  These
;;; procedures build goonix from a tree given to them: the flake of the tree
;;; passes the tree itself, another user an origin of a commit.  The recipe
;;; is that of the 'guix' package, with goonix's choices on top: the daemon
;;; (Haskell by default), the out-of-process CA decoder, the version and the
;;; channel metadata.
;;;
;;; This module is in the 'guix' directory, whose modules are compiled
;;; before the package modules: it refers to packages only when it is
;;; called, through 'package-ref'.
;;;
;;; Code:

(define %goonix-url
  "https://github.com/hurdkit/goonix.git")

(define (package-ref module name)
  (module-ref (resolve-interface module) name))

;; A tree that is already in the store, such as the tree of a flake.  As a
;; package source a file name would be copied into the store again, under
;; another name; this stands for the item itself.
(define-record-type <store-tree>
  (store-tree file)
  store-tree?
  (file store-tree-file))

(define-gexp-compiler (store-tree-compiler (tree <store-tree>) system target)
  (with-monad %store-monad
    (return (store-tree-file tree))))

(define (source-object source)
  (if (and (string? source) (direct-store-path? source))
      (store-tree source)
      source))

(define (goonix-version guix commit)
  "Return the version of goonix at COMMIT, or of a tree that is no commit
when COMMIT is #f: the release of Guix it builds on and the commit, as the
Nix flake of the tree spells it."
  (string-append (version-major+minor+point (package-version guix))
                 "-goonix." (if commit (string-take commit 7) "dirty")))

(define (without-origins inputs)
  "Return INPUTS without the origins among them.  In the 'guix' package
these are the bootstrap binaries and Guile tarballs of its test suite."
  (remove (match-lambda
            ((_ (? origin?) . _) #t)
            (_ #f))
          inputs))

(define* (goonix-package source
                         #:key commit
                         (haskell-daemon? #t)
                         (name (if haskell-daemon?
                                   "goonix"
                                   "goonix-cxx-daemon")))
  "Return goonix built from SOURCE, a goonix tree: a store item, an origin or
any file-like object.  COMMIT is the commit SOURCE is, or #f.  With
HASKELL-DAEMON?, the daemon is the Haskell one, otherwise the C++ one.

The test suite is not run, as in the Nix flake's package: it needs a store
of its own and runs for hours; run it from the development shell."
  (let* ((guix       (package-ref '(gnu packages package-management) 'guix))
         (ghc        (package-ref '(gnu packages haskell) 'ghc))
         (libarchive (package-ref '(gnu packages backup) 'libarchive))
         (version    (goonix-version guix commit)))
    (package
      (inherit guix)
      (name name)
      (version version)
      (source (source-object source))
      (arguments
       (substitute-keyword-arguments (package-arguments guix)
         ;; Upstream builds serially for bit-reproducible .go files; like
         ;; the Nix flake's package, build in parallel.
         ((#:parallel-build? _ #f) #t)
         ((#:tests? _ #f) #f)
         ((#:configure-flags flags)
          #~(append
             (list #$(string-append "--with-channel-url=" %goonix-url)
                   ;; goonix's commits are not signed for channel
                   ;; authentication: the default introduction is upstream's.
                   "--without-channel-introduction"
                   #$@(if commit
                          (list (string-append "--with-channel-commit="
                                               commit))
                          '())
                   ;; configure's choice is explicit, not its probe for GHC.
                   #$(if haskell-daemon?
                         "--enable-haskell-daemon"
                         "--disable-haskell-daemon"))
             (remove (lambda (flag)
                       (string-prefix? "--with-channel-commit=" flag))
                     #$flags)))
         ((#:phases phases)
          #~(modify-phases #$phases
              ;; The inherited 'bootstrap' writes upstream's version into
              ;; .tarball-version before autoreconf; the version field does
              ;; not reach it.  'guix --version' and the daemon's take theirs
              ;; from the generated configure script.
              (add-after 'bootstrap 'set-goonix-version
                (lambda _
                  (substitute* "configure"
                    ((#$(regexp-quote (package-version guix)))
                     #$version))))
              ;; Only the test suite uses the bootstrap binaries.
              (delete 'copy-bootstrap-guile)))))
      (native-inputs
       (if haskell-daemon?
           (modify-inputs (package-native-inputs guix)
             (prepend ghc))
           (package-native-inputs guix)))
      (inputs
       (modify-inputs (without-origins (package-inputs guix))
         ;; The out-of-process CA decoder, goonix-ca-scan.
         (prepend libarchive)))
      (home-page "https://github.com/hurdkit/goonix")
      (synopsis "Fork of GNU Guix with a content-addressed store and flakes")
      (description
       "goonix is a fork of GNU Guix, the functional package manager.  It
adds a content-addressed store, flakes and a build daemon written in
Haskell to Guix, whose package collection it keeps unchanged."))))

(define* (goonix-daemon-package source #:key commit)
  "Return the Haskell daemon of the goonix tree SOURCE alone, built with
Cabal from its daemon directory, with its sandbox helper and the
out-of-process CA decoder.  COMMIT is as for 'goonix-package'.

The daemon finds the 'guix' command through the GUIX environment variable;
its own bin and libexec directories are those of this package."
  (let ((guix                (package-ref '(gnu packages package-management)
                                          'guix))
        (haskell-build-system (package-ref '(guix build-system haskell)
                                           'haskell-build-system))
        (guile      (package-ref '(gnu packages guile) 'guile-3.0))
        (ghc-network (package-ref '(gnu packages haskell-xyz) 'ghc-network))
        (libgcrypt  (package-ref '(gnu packages gnupg) 'libgcrypt))
        (sqlite     (package-ref '(gnu packages sqlite) 'sqlite))
        (zlib       (package-ref '(gnu packages compression) 'zlib))
        (bzip2      (package-ref '(gnu packages compression) 'bzip2))
        (libarchive (package-ref '(gnu packages backup) 'libarchive))
        (slirp4netns (package-ref '(gnu packages containers) 'slirp4netns)))
    (package
      (name "guix-daemon-hs")
      (version (goonix-version guix commit))
      (source (source-object source))
      (build-system haskell-build-system)
      (arguments
       (list
        ;; The suites need the store vectors and a proxy path; they are run
        ;; on their own, as in the Nix flake's package.
        #:tests? #f
        #:haddock? #f
        #:phases
        #~(modify-phases %standard-phases
            (add-after 'unpack 'enter-daemon-directory
              (lambda _
                (chdir "daemon")))
            (add-before 'configure 'generate-configuration
              (lambda* (#:key outputs system #:allow-other-keys)
                (let ((out (assoc-ref outputs "out")))
                  (mkdir-p "src/Goonix")
                  (invoke "guile" "--no-auto-compile" "make-config.scm"
                          "src/Goonix/Config.hs" (%store-directory)
                          "/var/guix" "/var/log/guix" "/etc/guix"
                          (string-append out "/bin")
                          (string-append out "/libexec")
                          (string-append out "/share/locale")
                          system
                          "https://bordeaux.guix.gnu.org https://ci.guix.gnu.org"
                          "../guix/store/schema.sql"
                          ;; slirp4netns the way upstream packs it:
                          ;; a runtime input on Linux targets only, so a
                          ;; Hurd cross-build records no path (the daemon
                          ;; treats "" as none).  Never a native input:
                          ;; that would demand a Hurd slirp4netns.
                          #$(if (target-linux?)
                                (file-append slirp4netns "/bin/slirp4netns")
                                "")))))
            (add-after 'install 'install-helpers
              (lambda* (#:key outputs #:allow-other-keys)
                (let* ((out     (assoc-ref outputs "out"))
                       (bin     (string-append out "/bin"))
                       (libexec (string-append out "/libexec")))
                  (mkdir-p libexec)
                  ;; The libutil sources include config.h; without a
                  ;; configure run, provide the macros they read, as the
                  ;; Nix flake's package does.
                  (mkdir-p "ca-scan-build")
                  (call-with-output-file "ca-scan-build/config.h"
                    (lambda (port)
                      (for-each (lambda (macro)
                                  (format port "#define ~a 1~%" macro))
                                ;; Linux-only facilities: statx, close_range
                                ;; and the sched affinity calls are absent on
                                ;; GNU/Hurd, whose libutil takes the plain
                                ;; lstat/fstat paths (util.cc, affinity.cc).
                                (append '("HAVE_SCHED_H" "HAVE_STRSIGNAL"
                                          "HAVE_POSIX_FALLOCATE")
                                        ;; Chosen on the host side: the build
                                        ;; side has no 'target-linux?'.
                                        '#$(if (target-linux?)
                                               '("HAVE_SCHED_SETAFFINITY"
                                                 "HAVE_STATX" "HAVE_CLOSE_RANGE"
                                                 "HAVE_LINUX_CLOSE_RANGE_H")
                                               '())))))
                  (invoke "g++" "-O2" "-std=c++20" "-DHAVE_CONFIG_H"
                          "-Ica-scan-build" "-I../nix/libutil"
                          "../nix/goonix-ca-scan.cc" "../nix/libutil/util.cc"
                          "../nix/libutil/affinity.cc"
                          "-lz" "-larchive"
                          "-o" (string-append libexec "/goonix-ca-scan"))
                  (invoke "gcc" "-O2" "-c" "cbits/helpers.c"
                          "-o" "sandbox-helpers.o")
                  (invoke "g++" "-O2" "-std=c++17" "sandbox/guix-sandbox.cc"
                          "sandbox-helpers.o"
                          "-o" (string-append bin "/guix-sandbox"))))))))
      (native-inputs (list guile))
      (inputs (append (list ghc-network libgcrypt sqlite zlib bzip2 libarchive)
                      (if (target-linux?) (list slirp4netns) '())))
      (home-page "https://github.com/hurdkit/goonix")
      (synopsis "Build daemon of goonix, written in Haskell")
      (description
       "The Haskell build daemon of goonix, built alone from the Cabal
project of the goonix tree, with its sandbox helper and the
out-of-process decoder of content-addressed items.")
      (license (package-license guix)))))

;;; goonix-package.scm ends here
