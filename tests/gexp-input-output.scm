;;; GNU Guix --- Functional package management for GNU
;;; Copyright © 2026 the Guix authors

(define-module (test-gexp-input-output)
  #:use-module (guix gexp)
  #:use-module (guix store)
  #:use-module (guix monads)
  #:use-module (guix grafts)
  #:use-module (guix derivations)
  #:use-module (guix packages)
  #:use-module (guix build-system trivial)
  #:use-module (guix tests)
  #:use-module (gnu packages bootstrap)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-64))

;;; An input that names an output, in a G-expression: that output is an
;;; input of what the G-expression lowers to, however the input is written.
;;; Written as '#$(gexp-input PACKAGE "OUTPUT")' or below 'file-append', the
;;; builder got the file name of OUTPUT while the derivation had only "out"
;;; as its input, so OUTPUT was missing where the builder ran.
;;; What has no "out" got it as an input all the same, and a derivation that
;;; asks for an output its input lacks is not built.

(test-begin "gexp-input-output")

(define %store
  (open-connection-for-tests))

;; Grafts can trigger builds, and the one build here is of what the bootstrap
;; Guile runs.
(%graft? #f)

(define two
  ;; A package with two outputs.
  (package
    (name "two") (version "0") (source #f)
    (build-system trivial-build-system)
    (outputs '("out" "extra"))
    (arguments
     (list #:guile %bootstrap-guile
           #:builder #~(begin (mkdir #$output) (mkdir #$output:extra))))
    (home-page #f) (synopsis #f) (description #f) (license #f)))

(define extra-only
  ;; A file whose derivation has one output, and it is not "out".
  (computed-file "extra-only" #~(mkdir #$output:extra)
                 #:guile %bootstrap-guile))

(define (lowered exp)
  (run-with-store %store
    (lower-gexp exp
                #:guile-for-build
                (package-derivation %store %bootstrap-guile))))

(define* (outputs-of-two exp #:optional (two two))
  "Return the sorted outputs of TWO that EXP, once lowered, has as inputs."
  (let ((two (derivation-file-name
              (run-with-store %store (lower-object two)))))
    (sort (delete-duplicates
           (append-map (lambda (input)
                         (if (string=? (derivation-file-name
                                        (derivation-input-derivation input))
                                       two)
                             (derivation-input-sub-derivations input)
                             '()))
                       (lowered-gexp-inputs (lowered exp))))
          string<?)))

(define (names-extra? exp)
  "Whether the builder of EXP holds the file name of TWO's \"extra\" output."
  (string-contains (object->string (lowered-gexp-sexp (lowered exp)))
                   (derivation->output-path (package-derivation %store two)
                                            "extra")))

(test-equal "ungexp with the output: the output is the input"
  '("extra")
  (outputs-of-two #~(symlink #$two:extra #$output)))

(test-equal "a gexp-input in a list: the output is the input"
  '("extra")
  (outputs-of-two #~(symlink #$@(list (gexp-input two "extra")) #$output)))

;; The reference itself stays an input, "out", as it was: the derivations of
;; what is written this way and has the output as an input by other means do
;; not change.
(test-equal "ungexp of a gexp-input: the output is an input"
  '("extra" "out")
  (let ((exp #~(symlink #$(gexp-input two "extra") #$output)))
    (and (names-extra? exp)
         (outputs-of-two exp))))

(test-equal "environment-variable and named output together"
  (list (object->string (derivation->output-path
                         (package-derivation %store two)))
        '("extra" "out"))
  (let* ((exp #~(begin
                  (symlink #$(gexp-input two "extra") #$output)
                  (display #$(environment-variable "TWO" two))))
         (lowered (lowered exp)))
    (list (assoc-ref (lowered-gexp-environment lowered) "TWO")
          (and (names-extra? exp) (outputs-of-two exp)))))

(test-equal "file-append over a gexp-input: the output is an input"
  '("extra" "out")
  (let ((exp #~(symlink #$(file-append (gexp-input two "extra") "/x")
                        #$output)))
    (and (names-extra? exp)
         (outputs-of-two exp))))

(test-equal "ungexp-native of a gexp-input: the output is an input"
  '("extra" "out")
  (outputs-of-two #~(symlink #+(gexp-input two "extra") #$output)))

;; The reference stays an input only where there is such an output.
(test-equal "what has no \"out\": the output alone is an input"
  '(("extra") ("extra"))
  (list (outputs-of-two #~(symlink #$(gexp-input extra-only "extra") #$output)
                        extra-only)
        (outputs-of-two #~(symlink #$(file-append
                                      (gexp-input extra-only "extra") "/x")
                                   #$output)
                        extra-only)))

(test-assert "what has no \"out\": what names its output is built"
  (let* ((exp  #~(symlink #$(gexp-input extra-only "extra") #$output))
         (drv  (run-with-store %store
                 (gexp->derivation "names-extra" exp)
                 #:guile-for-build
                 (package-derivation %store %bootstrap-guile)))
         (item (derivation->output-path
                (run-with-store %store (lower-object extra-only))
                "extra")))
    (and (build-derivations %store (list drv))
         (string=? (readlink (derivation->output-path drv)) item))))

(test-end "gexp-input-output")
