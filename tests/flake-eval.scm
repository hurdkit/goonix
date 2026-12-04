;;; goonix: tests for the evaluation of flakes.
;;; GNU Guix --- Functional package management for GNU
;;; Copyright © 2026 goonix contributors
;;;
;;; This file is part of GNU Guix.
;;;
;;; GNU Guix is free software: you can redistribute it and/or modify it
;;; under the terms of the GNU General Public License as published by
;;; the Free Software Foundation, either version 3 of the License, or
;;; (at your option) any later version.

(define-module (test-flake-eval)
  #:use-module (guix flakes lock)
  #:use-module (guix flakes resolve)
  #:use-module (guix flakes syntax)
  #:use-module (guix flakes evaluate)
  #:use-module (guix flakes support)
  #:use-module ((guix pure-eval) #:select (pure-eval-supported? call-with-evaluator))
  #:use-module ((guix scripts flake) #:select (flake-package-derivation))
  #:use-module ((guix git) #:select (%repository-cache-directory))
  #:use-module (guix store)
  #:use-module ((guix config) #:select (%guile))
  #:use-module (guix derivations)
  #:use-module (guix monads)
  #:use-module (guix gexp)
  #:use-module ((guix grafts) #:select (graft graft-derivation))
  #:use-module (guix packages)
  #:use-module ((guix profiles) #:select (profile-manifest manifest-entries
                                           manifest-entry-item
                                           manifest-entry-dependencies))
  #:use-module ((guix secrets age) #:select (generate-x25519-identity
                                             x25519-identity-public
                                             encrypt-age
                                             decrypt-age-file))
  #:use-module (rnrs bytevectors)
  #:use-module (guix tests)
  #:use-module (guix tests git)
  #:use-module ((guix channels)
                #:select (channel-name channel-url channel-commit))
  #:use-module ((guix utils) #:select (call-with-temporary-directory))
  #:use-module ((guix build utils)
                #:select (mkdir-p with-directory-excursion
                          delete-file-recursively))
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-26)
  #:use-module (srfi srfi-34)
  #:use-module (srfi srfi-64))

(test-begin "flake-eval")

(define %store (open-connection-for-tests))

;; The evaluator runs in a container.
(unless (pure-eval-supported?)
  (test-skip 100))

(define (contents file)
  (call-with-input-file file get-string-all))

(define (write-file file text)
  (mkdir-p (dirname file))
  (call-with-output-file file
    (lambda (port) (display text port))))

(define (git directory . arguments)
  (let* ((pipe (apply open-pipe* OPEN_READ (git-command) "-C" directory
                      arguments))
         (output (string-trim-right (get-string-all pipe))))
    (unless (zero? (close-pipe pipe))
      (error "git failed" arguments))
    output))

(define (commit! directory . files)
  "Add FILES, pairs of a name and a text, to the repository in DIRECTORY,
which is made if need be; commit, and return the commit."
  (with-git-repository directory
      `(,@(map (match-lambda
                 ((name . text) `(add ,name ,text)))
               files)
        (commit "a commit"))
    (git directory "rev-parse" "HEAD")))

(define %counter 0)

(define (call-with-workspace proc)
  "Call PROC with a new directory.  It is below the current directory, since
the container has a /tmp of its own; checkouts and evaluations are cached
below it."
  (set! %counter (+ 1 %counter))
  (let ((directory (string-append (getcwd) "/t-flake-eval-"
                                  (number->string (getpid)) "-"
                                  (number->string %counter)))
        (cache     (getenv "XDG_CACHE_HOME")))
    (dynamic-wind
      (lambda ()
        (mkdir-p directory)
        (setenv "XDG_CACHE_HOME" (string-append directory "/cache")))
      (lambda ()
        (parameterize ((%repository-cache-directory
                        (string-append directory "/checkouts")))
          (hash-clear! %evaluations)
          (proc directory)))
      (lambda ()
        (if cache
            (setenv "XDG_CACHE_HOME" cache)
            (unsetenv "XDG_CACHE_HOME"))
        (delete-file-recursively directory)))))

(define-syntax-rule (with-workspace directory body ...)
  (call-with-workspace (lambda (directory) body ...)))

(define-syntax-rule (raises? body ...)
  (guard (condition (#t #t))
    body ...
    #f))

(define %modules
  ;; What the test flakes use.
  "(use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))")

(define %tool
  ;; A package that builds with the bootstrap Guile alone.  Its builder
  ;; writes TEXT, a gexp, to its output.
  "(define* (tool name text #:key (inputs '()) (propagated-inputs '())
                                (source #f))
     (package
       (name name) (version \"0\") (source source)
       (build-system trivial-build-system)
       (arguments
        (list #:guile %bootstrap-guile
              #:builder
              #~(call-with-output-file #$output
                  (lambda (port) (display #$text port)))))
       (inputs inputs)
       (propagated-inputs propagated-inputs)
       (home-page #f) (synopsis #f) (description #f) (license #f)))")

(define (flake-text fields . body)
  "Return the text of a flake.scm with FIELDS, a list of S-expressions such
as (inputs ...), whose 'outputs' procedure has the texts of BODY as its
body, after the definitions the tests share."
  (format #f "(flake (format 1)~%~{ ~s~%~} (outputs (lambda (in)~%~a~%~a~%\
~{~a~%~})))~%"
          fields %modules %tool body))

(define (flake! directory fields . body)
  "Make DIRECTORY a checkout that tracks a flake.scm, and return it."
  (commit! directory `("flake.scm" . ,(apply flake-text fields body)))
  directory)

(define (write-vault-declaration directory declarations)
  "Write DECLARATIONS as data-only vault metadata for evaluation tests."
  (write-file (string-append directory "/secrets/vault.scm")
              (format #f "(vault (format 1) (recipients (owner \"~a\")) (secrets ~a))"
                      (x25519-identity-public (generate-x25519-identity))
                      (string-join declarations " "))))

(define (secret-vault! directory . declarations)
  (write-vault-declaration directory declarations)
  (git directory "add" "secrets/vault.scm"))

(define (output-name derivation)
  (derivation->output-path derivation))

(define (built derivation)
  "Build DERIVATION and return the text of its output."
  (build-derivations %store (list derivation))
  (contents (output-name derivation)))

(define (built-output derivation)
  "Build DERIVATION and return its output file name."
  (build-derivations %store (list derivation))
  (output-name derivation))


(test-assert "secret references give the same derivation with any identity"
  (with-workspace directory
    (let* ((recipient (generate-x25519-identity))
           (other (generate-x25519-identity))
           (recipient-file (string-append directory "/recipient"))
           (other-file (string-append directory "/other")))
      (write-file recipient-file (string-append recipient "\n"))
      (write-file other-file (string-append other "\n"))
      (commit! directory
               `("flake.scm" . ,(flake-text '()
                   "`((packages (sample . ,(tool \"sample\" (secret in 'token)))))"))
               `("secrets/vault.scm" . ,(format #f
                   "(vault (format 1) (recipients (owner \"~a\")) (secrets (token (kind password) (for owner))))"
                   (x25519-identity-public recipient)))
               `("secrets/token.age" . ,(encrypt-age (string->utf8 "not used by evaluation")
                                                     (list (x25519-identity-public recipient)))))
      (let ((evaluate (lambda (identity)
                        (setenv "GUIX_SECRETS_IDENTITY" identity)
                        (derivation-file-name
                         (evaluate-flake %store directory 'packages 'sample)))))
        (let ((first (evaluate recipient-file))
              (second (evaluate other-file))
              (third (begin (unsetenv "GUIX_SECRETS_IDENTITY")
                            (evaluate #f))))
          (and (string=? first second) (string=? first third)))))))

(test-assert "a public half is available as a tracked file"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret-public in 'guest)))))")
    (secret-vault! directory "(guest (kind ssh-key) (for owner))")
    (write-file (string-append directory "/secrets/guest.pub")
                "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIpublic\n")
    (git directory "add" "secrets/guest.pub")
    (git directory "-c" "user.name=Goonix" "-c" "user.email=goonix@example.org"
         "commit" "-m" "public half")
    (let ((derivation (evaluate-flake %store directory 'packages 'sample)))
      (build-derivations %store (list derivation))
      (and (string-contains (contents (derivation->output-path derivation))
                            "/secrets/guest.pub")
           (not (string-contains (contents (derivation->output-path derivation))
                                 "PRIVATE KEY"))))))

(test-equal "local options feed flake evaluation without changing the repository"
  "machine-value"
  (with-workspace directory
    (flake! directory '((options (machine string "default" "Machine value")))
            "`((packages (sample . ,(tool \"sample\" (option in 'machine)))))")
    (write-file (string-append directory "/flake.local.scm")
                "(flake-local (version 1) (options (machine \"machine-value\")))")
    (built (evaluate-flake %store directory 'packages 'sample))))

(test-assert "local input overrides still parse alongside options"
  (with-workspace directory
    (let ((input (string-append directory "/input")))
      (mkdir input)
      (write-file (string-append directory "/flake.local.scm")
                  "(flake-local (version 1) (inputs (dep (local \"input\"))) (options (machine \"x\")))")
      (and (string=? "input" (flake-input-path (assq-ref (read-local-overrides directory) 'dep)))
           (string=? "x" (assq-ref (read-local-options directory) 'machine))))))

(test-assert "duplicate local options are refused"
  (with-workspace directory
    (write-file (string-append directory "/flake.local.scm")
                "(flake-local (version 1) (options (machine \"x\")) (options (machine \"y\")))")
    (raises? (read-local-options directory))))

(test-assert "secret names cannot escape their runtime directory"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret in '..)))))")
    (secret-vault! directory "(token (kind file) (for owner))")
    (write-file (string-append directory "/fixture-name") "dotdot")
    (git directory "add" "fixture-name")
    (raises? (evaluate-flake %store directory 'packages 'sample #:cache? #f))))

(test-assert "secret names cannot contain a slash"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret in 'a/b)))))")
    (secret-vault! directory "(token (kind file) (for owner))")
    (write-file (string-append directory "/fixture-name") "slash")
    (git directory "add" "fixture-name")
    (raises? (evaluate-flake %store directory 'packages 'sample #:cache? #f))))

(test-assert "secret names cannot end in a dot"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret in 'token.)))))")
    (secret-vault! directory "(token (kind file) (for owner))")
    (write-file (string-append directory "/fixture-name") "trailing-dot")
    (git directory "add" "fixture-name")
    (raises? (evaluate-flake %store directory 'packages 'sample #:cache? #f))))

(test-assert "secret references require a declaration"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret in 'missing)))))")
    (write-file (string-append directory "/fixture-name") "missing-declaration")
    (git directory "add" "fixture-name")
    (raises? (evaluate-flake %store directory 'packages 'sample #:cache? #f))))

(test-assert "secret-public requires an ssh-key declaration"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret-public in 'guest)))))")
    (secret-vault! directory "(guest (kind file) (for owner))")
    (write-file (string-append directory "/secrets/guest.pub") "ssh-ed25519 public\n")
    (raises? (evaluate-flake %store directory 'packages 'sample))))

(test-assert "secret-public refuses a private identity in the public path"
  (with-workspace directory
    (flake! directory '()
            "`((packages (sample . ,(tool \"sample\" (secret-public in 'guest)))))")
    (secret-vault! directory "(guest (kind ssh-key) (for owner))")
    (write-file (string-append directory "/secrets/guest.pub")
                "AGE-SECRET-KEY-1not-a-real-key\n")
    (git directory "add" "secrets/guest.pub")
    (git directory "-c" "user.name=Goonix" "-c" "user.email=goonix@example.org"
         "commit" "-m" "private half in public path")
    (raises? (evaluate-flake %store directory 'packages 'sample))))

(test-assert "the evaluator cannot read identities, decrypt, or read outside files"
  (with-workspace directory
    (let* ((identity (generate-x25519-identity))
           (identity-file (string-append directory "/identity"))
           (vault (string-append directory "/vault"))
           (outside (string-append directory "/outside"))
           (script (string-append directory "/probe.scm"))
           (cipher (encrypt-age (string->utf8 "outside secret") (list (x25519-identity-public identity)))))
      (write-file identity-file (string-append identity "\n"))
      (write-file (string-append vault "/vault.scm")
                  (format #f "(vault (format 1) (recipients (owner \"~a\")) (secrets (token (kind password) (for owner))))"
                          (x25519-identity-public identity)))
      (write-file (string-append vault "/token.age") cipher)
      (write-file outside "outside secret")
      (write-file script
                  (format #f "(use-modules (guix secrets vault) (guix secrets age) (ice-9 rdelim) (ice-9 textual-ports))
(define (try name thunk)
  (catch #t
    (lambda () (thunk) (error \"access was allowed\" name))
    (lambda args
      (unless (or (and (eq? 'system-error (car args))
                       (= (car (list-ref args 4)) 2))
                  (and (equal? \"read-identity\" name)
                       (eq? 'misc-error (car args))))
        (error \"unexpected evaluator error\" name args)))))
(try \"identity\" (lambda () (call-with-input-file ~s get-line)))
(try \"read-identity\" (lambda () (read-identity ~s)))
(try \"decrypt\" (lambda ()
  (let ((v (call-with-input-file ~s read-vault)))
    (show-secret ~s v 'token (read-identity ~s)))))
(try \"outside\" (lambda () (call-with-input-file ~s get-line)))"
                          identity-file identity-file
                          (string-append vault "/vault.scm") vault identity-file outside))
      (and (file-exists? identity-file)
           (file-exists? (string-append vault "/token.age"))
           (file-exists? outside)
           (string=? "outside secret"
                     (utf8->string (decrypt-age-file cipher (list identity))))
           (call-with-evaluator
            (list %guile "--no-auto-compile" "-c" (contents script))
            (lambda (in out) (close-port in) (close-port out) #t)
            #:load-path (list (evaluator-sources %store)))))))
(test-equal "an output is the derivation of the same package outside a flake"
  (derivation-file-name
   (package-derivation
    %store
    (eval `(begin ,@(call-with-input-string
                        (string-append "(" %modules %tool
                                       "(tool \"sample\" \"text\"))")
                      read))
          (make-fresh-user-module))))
  (with-workspace directory
    (derivation-file-name
     (evaluate-flake %store
                     (flake! directory '()
                             "`((packages (sample . ,(tool \"sample\" \
\"text\"))))")
                     'packages 'sample))))

(test-equal "an output builds"
  "text"
  (with-workspace directory
    (built (evaluate-flake %store
                           (flake! directory '()
                                   "`((packages (sample . ,(tool \
\"sample\" \"text\"))))")
                           'packages 'sample))))

(test-equal "options have a type, a default, and values from outside"
  '("one" "two" "3" #t #t)
  (with-workspace directory
    (flake! directory
            '((options (variant string "one" "Which one")
                       (count integer 1 "How many")))
            "`((packages (sample . ,(tool \"sample\"
  (if (= 1 (option in 'count))
      (option in 'variant)
      (number->string (option in 'count)))))))")
    (let ((sample (lambda options
                    (built (evaluate-flake %store directory
                                           'packages 'sample
                                           #:options options)))))
      (list (sample)
            (sample '(variant . "two"))
            ;; Text from a command line is converted.
            (sample '(count . "3"))
            (raises? (sample '(count . "many")))
            (raises? (sample '(absent . "x")))))))

(test-assert "what the flake prints is not taken for an answer"
  (with-workspace directory
    (derivation?
     (evaluate-flake %store
                     (flake! directory '()
                             "(display \"(done)\") (newline)"
                             "`((packages (sample . ,(tool \"sample\" \
\"text\"))))")
                     'packages 'sample))))

(test-assert "an error in the flake is an error here"
  (with-workspace directory
    (raises?
     (evaluate-flake %store
                     (flake! directory '() "(error \"the flake fails\")")
                     'packages 'sample))))

(test-equal "outputs of every kind are listed, lowered or not"
  '((packages sample #t) (checks works #t)
    (templates basic #f) (surprises thing #f))
  (with-workspace directory
    (map (match-lambda
           ((kind name derivation)
            (list kind name (->bool derivation))))
         (evaluate-flake-outputs
          %store
          (flake! directory '()
                  "(define sample (tool \"sample\" \"text\"))"
                  "`((packages (sample . ,sample))
  (checks (works . ,sample))
  (templates (basic . \"templates/basic\"))
  (surprises (thing . 42)))")))))

(test-assert "a shell is listed as the profile 'guix shell' makes of it"
  ;; Its two packages collide, which 'guix shell' allows.
  (with-workspace directory
    (flake! directory '()
            "(define both
  (shell (packages (list (tool \"same\" \"one\") (tool \"same\" \"two\")))))"
            "`((shells (default . ,both)))")
    (match (evaluate-flake-outputs %store directory)
      ((('shells 'default listed))
       (string=? listed
                 (derivation-file-name
                  (evaluate-flake-shell %store directory 'default
                                        #:graft? #f)))))))

(test-equal "the commit of the tree is known when it has no changes"
  '(#t #f)
  (with-workspace directory
    (let* ((commit (commit! directory
                            `("flake.scm"
                              . ,(flake-text
                                  '()
                                  "`((packages (sample . ,(tool \"sample\"
  (or (self-revision in) \"changed\")))))"))))
           (sample (lambda ()
                     (built (evaluate-flake %store directory
                                            'packages 'sample))))
           (clean  (sample)))
      (write-file (string-append directory "/flake.scm")
                  (string-append (contents (string-append directory
                                                          "/flake.scm"))
                                 "\n"))
      (list (string=? commit clean)
            (string=? commit (sample))))))


;;;
;;; The flake's own files.
;;;

(define %with-source
  "`((packages (sample . ,(tool \"sample\" \"text\"
  #:source (source-set in \"one\" \"sub\")))))")

(test-equal "a source set changes with its files and with nothing else"
  '(#t #f)
  (with-workspace directory
    (commit! directory `("flake.scm" . ,(flake-text '() %with-source))
             '("one" . "1") '("two" . "2") '("sub/three" . "3"))
    (let* ((sample (lambda ()
                     (derivation-file-name
                      (evaluate-flake %store directory 'packages 'sample))))
           (first  (sample)))
      (write-file (string-append directory "/two") "changed")
      (let ((second (sample)))
        (write-file (string-append directory "/sub/three") "changed")
        (list (string=? first second)
              (string=? first (sample)))))))

(test-assert "a source set includes a named directory but not a file's siblings"
  (with-workspace directory
    (let ((tree (string-append directory "/tree")))
      (for-each (lambda (name)
                  (write-file (string-append tree "/" name) name))
                '("a/b" "a/c" "a/d/e" "dir/one" "dir/sub/two"
                  "dir-other/three" "outside"))
      (let* ((context (make-context "x86_64-linux" #f '() tree #f '()))
             (file-set (source-set context "a/b"))
             (directory-set (source-set context "dir"))
             (shared-set (source-set context "a/b" "a/d/e")))
        (define (has? item name)
          (file-exists? (string-append item "/" name)))
        (and (has? file-set "a/b")
             (not (has? file-set "a/c"))
             (not (has? file-set "a/d/e"))
             (not (has? file-set "outside"))
             (has? directory-set "dir/one")
             (has? directory-set "dir/sub/two")
             (not (has? directory-set "dir-other/three"))
             (not (has? directory-set "a/b"))
             (has? shared-set "a/b")
             (has? shared-set "a/d/e")
             (not (has? shared-set "a/c")))))))

(test-assert "a source set does not reach through a symbolic link"
  (with-workspace directory
    (let ((project (string-append directory "/project"))
          (outside (string-append directory "/outside")))
      (write-file (string-append outside "/secret") "secret")
      (mkdir-p project)
      (symlink outside (string-append project "/link"))
      (commit! project
               `("flake.scm"
                 . ,(flake-text
                     '()
                     "`((packages (sample . ,(tool \"sample\" \"text\"
  #:source (source-set in \"link/secret\")))))"))
               '("one" . "1"))
      (git project "add" "link")
      (raises? (evaluate-flake %store project 'packages 'sample)))))


;;;
;;; The cache.
;;;

(define (starts thunk)
  "Return the number of evaluators that THUNK starts."
  (let ((before (evaluator-starts)))
    (thunk)
    (- (evaluator-starts) before)))

(test-equal "an evaluation is cached until something it depends on changes"
  '(1 0 0 1 1 0)
  (with-workspace directory
    (flake! directory '((options (variant string "one" "Which one")))
            "`((packages (sample . ,(tool \"sample\" (option in \
'variant)))))")
    (let ((evaluate (lambda options
                      (lambda ()
                        ;; Forget what this process remembers: the next
                        ;; command is another process.
                        (hash-clear! %evaluations)
                        (evaluate-flake %store directory 'packages 'sample
                                        #:options options)))))
      (list (starts (evaluate))
            (starts (evaluate))
            ;; A file that is not tracked is not part of the flake.
            (begin
              (write-file (string-append directory "/untracked") "x")
              (starts (evaluate)))
            (starts (evaluate '(variant . "two")))
            (begin
              (write-file (string-append directory "/flake.scm")
                          (string-append
                           (contents (string-append directory "/flake.scm"))
                           "\n"))
              (starts (evaluate)))
            (starts (evaluate))))))


;;;
;;; Grafts and build options.
;;;

(define (grafted-text unique)
  "Return the definitions of a package 'user' whose dependency has a
replacement.  Lowering 'user' with grafts needs the references of 'user'
without them, so the evaluator builds or substitutes that.  UNIQUE, a
string, makes the package new to the store."
  (string-append "(define dependency
  (package
    (inherit (tool \"dependency\" \"as it was\"))
    (replacement (tool \"dependency\" \"replaced\"))))
(define user
  (tool \"user\" #~(string-append " (object->string unique) " #$dependency)
        #:inputs (list dependency)))"))

(define (unique-text)
  "Return a string that no other run of these tests uses."
  (format #f "~a-~a-~a" (getpid) (current-time) %counter))

(define (local-package text name)
  "Return the package NAME that TEXT, definitions that come after those the
test flakes share, defines, evaluated in this process."
  (eval `(begin ,@(call-with-input-string
                      (string-append "(" %modules %tool text " "
                                     (symbol->string name) ")")
                    read))
        (make-fresh-user-module)))

(test-equal "the evaluator substitutes from the URLs of the command"
  "substituted from the URL of the command"
  (with-workspace directory
    (let* ((text        (grafted-text (unique-text)))
           (ungrafted   (package-derivation %store (local-package text 'user)
                                            #:graft? #f))
           (substitutes (string-append directory "/substitutes")))
      (flake! directory '() text "`((packages (user . ,user)))")
      (mkdir-p substitutes)
      ;; The daemon's own URL has nothing for it; this one has.
      (parameterize ((%substitute-directory substitutes))
        (with-derivation-substitute ungrafted
            "substituted from the URL of the command"
          (contents
           (derivation->output-path
            (flake-package-derivation
             %store (string-append directory "#user")
             `((graft? . #t)
               (substitutes? . #t)
               (substitute-urls ,(string-append "file://"
                                                substitutes)))))))))))

(test-assert "outputs are listed without grafts, and nothing is built"
  (with-workspace directory
    (let* ((text      (grafted-text (unique-text)))
           (ungrafted (derivation-file-name
                       (package-derivation %store (local-package text 'user)
                                           #:graft? #f))))
      (flake! directory '() text
              "`((packages (user . ,user)) (checks (user . ,user)))")
      (and (equal? `((packages user ,ungrafted) (checks user ,ungrafted))
                   (evaluate-flake-outputs %store directory))
           ;; Grafting would have built it to learn its references.
           (not (valid-path? %store
                             (derivation->output-path
                              (read-derivation-from-file ungrafted))))))))

(test-assert "a command grafts unless told not to"
  (with-workspace directory
    (let* ((text      (grafted-text (unique-text)))
           (ungrafted (derivation-file-name
                       (package-derivation %store (local-package text 'user)
                                           #:graft? #f)))
           (reference (string-append directory "#user"))
           (lowered   (lambda (opts)
                        (derivation-file-name
                         (flake-package-derivation %store reference opts)))))
      (flake! directory '() text "`((packages (user . ,user)))")
      (and (string=? ungrafted (lowered '((graft? . #f))))
           (not (valid-path? %store
                             (derivation->output-path
                              (read-derivation-from-file ungrafted))))
           (not (string=? ungrafted (lowered '((graft? . #t)))))
           (not (string=? ungrafted (lowered '())))))))

;;;
;;; Inputs.
;;;

(define (lock! directory)
  "Lock the flake in DIRECTORY and commit the lock; return DIRECTORY."
  (lock-flake directory)
  (commit! directory
           `("guix.lock"
             . ,(contents (string-append directory "/guix.lock"))))
  directory)

(define (child! directory)
  "Make DIRECTORY a flake whose package 'child' holds the text of its file
'version'."
  (commit! directory
           `("flake.scm"
             . ,(flake-text
                 '()
                 "`((packages (child . ,(tool \"child\"
  (call-with-input-file (self-file in \"version\")
    (@ (ice-9 textual-ports) get-string-all))))))"))
           '("version" . "1"))
  directory)

(define (parent! directory child name)
  "Make DIRECTORY a flake with the input 'child' from CHILD, whose package
NAME holds the file name of the child's package."
  (flake! directory
          `((inputs (child (git ,child))))
          (format #f "`((packages (~a . ,(tool ~s
  (input-output in 'child 'packages 'child)))))"
                  name name)))

(define (child-of derivation)
  "Return the text of the child that the parent DERIVATION was built with."
  (contents (built derivation)))

(define (call-with-handle-graft-fixture proc)
  "Call PROC with the flakes and the input's four relevant derivations.
The input package propagates a dependency with a replacement, so cumulative
grafting must rewrite both the direct input reference and that dependency."
  (with-workspace directory
    (let* ((input (string-append directory "/input"))
           (root  (string-append directory "/root")))
      (flake! input '()
              "(define original (tool \"original\" \"original\"))
(define replacement-package (tool \"replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))
(define provided (tool \"provided\" dependency
  #:propagated-inputs (list dependency)))"
              ;; All exported package objects use the ordinary 'packages'
              ;; handle path, including the dependency with a replacement.
              "`((packages (provided . ,provided) (original . ,original)
                           (replacement . ,replacement-package)
                           (dependency . ,dependency)))")
      (flake! root `((inputs (input (git ,input))))
              "(use-modules (guix profiles))
(define provided
  (input-output in 'input 'packages 'provided))
(define dependency
  (input-output in 'input 'packages 'dependency))
(define consumer
  (tool \"consumer\" #~(string-append #$provided \" \" #$dependency)
  #:inputs (list provided)))"
              "`((packages (consumer . ,consumer))
  (shells (default . ,(manifest
    (list (input-handle->manifest-entry provided))))))")
      (lock! root)
      (let ((input-of (lambda (name graft?)
                        (evaluate-flake %store input 'packages name
                                        #:graft? graft?))))
        (proc input root
              (input-of 'provided #f) (input-of 'provided #t)
              (input-of 'original #f) (input-of 'replacement #f))))))

(test-equal "the input fixture has a real replacement graft"
  (list #f #t #t)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     ;; Only the ungrafted input is built.  Compare .drv file names with
     ;; .drv file names; a grafted output is not built.
     (let ((closure (requisites %store (list (built-output plain-input)))))
       (list (string=? (derivation-file-name plain-input)
                       (derivation-file-name grafted-input))
             (->bool (find (cut string=? (derivation-file-name replacement-drv) <>)
                           (map derivation-input-path
                                (derivation-inputs grafted-input))))
             (->bool (find (cut string=? (derivation->output-path original) <>)
                           closure)))))))

(test-equal "a grafting command grafts over the same consumer base"
  (list #t #t #t)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((plain (evaluate-flake %store root 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store root 'packages 'consumer
                                     #:graft? #t))
            (base-inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       (list (not (string=? (derivation-file-name plain)
                            (derivation-file-name grafted)))
             (->bool (member (derivation-file-name plain) base-inputs))
             (string=? (derivation-file-name expected)
                       (derivation-file-name grafted)))))))

(test-equal "a handle in a consumer base names the ungrafted input"
  (list #t #f)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((plain (evaluate-flake %store root 'packages 'consumer
                                   #:graft? #f))
            (names (map derivation-input-path (derivation-inputs plain))))
       (list (->bool (find (cut string=? (derivation-file-name plain-input) <>) names))
             (find (cut string=? (derivation-file-name grafted-input) <>)
                   names))))))

(test-equal "a grafted consumer references the handle's grafted input"
  (list #t #t)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((consumer (evaluate-flake %store root 'packages 'consumer
                                      #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs consumer)))
            (expected
             (graft-derivation %store
               (evaluate-flake %store root 'packages 'consumer #:graft? #f)
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; Compare .drv identities; never build the grafted consumer.
       (list (string=? (derivation-file-name expected)
                       (derivation-file-name consumer))
             (->bool (member (derivation-file-name grafted-input)
                             (map derivation-input-path
                                  (derivation-inputs expected)))))))))

(test-equal "an ungrafted consumer keeps the original input closure"
  (list #t #f #t #f)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((consumer (evaluate-flake %store root 'packages 'consumer
                                      #:graft? #f))
            (out (built-output consumer))
            (refs (references %store out))
            (closure (requisites %store (list out))))
       (list (->bool (find (cut string=? (derivation->output-path plain-input) <>) refs))
             (find (cut string=? (derivation->output-path grafted-input) <>) refs)
             (->bool (find (cut string=? (derivation->output-path original) <>) closure))
             (find (cut string=? (derivation->output-path replacement-drv) <>) closure))))))

(define (derivation-builder-source derivation)
  "Return DERIVATION's builder script, not its interpreter or .drv text."
  (match (filter (cut string-suffix? "-builder" <>)
                 (derivation-sources derivation))
    ((source) source)
    (sources (error "expected one derivation builder source" sources))))

(test-assert "a manifest entry of a handle keeps its grafted input"
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((profile (evaluate-flake-shell %store root 'default
                                           #:graft? #t #:bootstrap? #t))
            (text (contents (derivation-builder-source profile)))
            (expected (derivation->output-path grafted-input)))
       ;; Bootstrap shell lowering has no profile hooks or locale inputs.
       ;; Read its separate builder source without building the profile.
       (string-contains text expected)))))

(test-equal "cached handle answers retain their base and leaf graft derivations"
  (list #t #t #t #t #t #t)
  (call-with-handle-graft-fixture
   (lambda (input root plain-input grafted-input original replacement-drv)
     (let* ((plain-before (evaluate-flake %store root 'packages 'consumer
                                         #:graft? #f))
           (lower (lambda ()
                    (evaluate-flake %store root 'packages 'consumer
                                    #:graft? #t)))
            (first (lower))
            (starts (evaluator-starts))
            (second (lower))
            (same-process (= starts (evaluator-starts))))
       ;; Force the next lookup through the on-disk evaluation cache.  Its
       ;; handle response must retain the same derivations and graft inputs.
       (hash-clear! %evaluations)
       (let* ((third (lower))
              ;; Measure the third lookup before evaluating the profile:
              ;; evaluate-flake-shell starts an evaluator of its own when its
              ;; evaluation is not cached, as seen at the base and the fix.
              (starts-after-cache (evaluator-starts))
              (profile (evaluate-flake-shell %store root 'default
                                             #:graft? #t #:bootstrap? #t))
              (profile-text (contents (derivation-builder-source profile)))
              (graft-inputs (map derivation-input-path
                                 (derivation-inputs first))))
         (list same-process
               (not (equal? (derivation-file-name plain-before)
                            (derivation-file-name first)))
               (equal? (derivation-file-name first)
                       (derivation-file-name second))
               (equal? (derivation-file-name first)
                       (derivation-file-name third))
               (= starts starts-after-cache)
               ;; No grafted output or profile is realised in this check.
               (and (member (derivation-file-name grafted-input) graft-inputs)
                    (string-contains profile-text
                                     (derivation->output-path grafted-input))
                    (not (string-contains profile-text
                                          (derivation->output-path original))))))))))

(test-equal "an input that is a flake is evaluated with its own inputs"
  "1"
  (with-workspace directory
    (let* ((child  (child! (string-append directory "/child")))
           (parent (parent! (string-append directory "/parent") child
                            "parent"))
           (root   (lock!
                    (flake! (string-append directory "/root")
                            `((inputs (parent (git ,parent))))
                            "`((packages (parent . ,(input-output in \
'parent 'packages 'parent))))"))))
      (child-of (evaluate-flake %store root 'packages 'parent)))))

(test-equal "two pinned inputs keep two revisions of a third under one root"
  '("1" "2" "3" "3")
  (with-workspace directory
    (let* ((child (child! (string-append directory "/child")))
           (left  (lock! (parent! (string-append directory "/left") child
                                  "left")))
           (_     (commit! child '("version" . "2")))
           (right (lock! (parent! (string-append directory "/right") child
                                  "right")))
           (_     (commit! child '("version" . "3")))
           (root  (lambda (name . fields)
                    (lock!
                     (flake! (string-append directory "/" name)
                             `((inputs (child (git ,child))
                                       (left (git ,left) ,@fields)
                                       (right (git ,right) ,@fields)))
                             "`((packages
  (left . ,(input-output in 'left 'packages 'left))
  (right . ,(input-output in 'right 'packages 'right))))"))))
           (pinned (root "pinned" '(pinned)))
           (shared (root "shared")))
      (list (child-of (evaluate-flake %store pinned 'packages 'left))
            (child-of (evaluate-flake %store pinned 'packages 'right))
            ;; By default there is one child: the root's.
            (child-of (evaluate-flake %store shared 'packages 'left))
            (child-of (evaluate-flake %store shared 'packages 'right))))))

(test-equal "replacing the input of one input changes that one only"
  '(#f #t "other")
  (with-workspace directory
    (let* ((child (child! (string-append directory "/child")))
           (other (child! (string-append directory "/other")))
           (_     (commit! other '("version" . "other")))
           (left  (parent! (string-append directory "/left") child "left"))
           (right (parent! (string-append directory "/right") child "right"))
           (root  (lambda (name . fields)
                    (lock!
                     (flake! (string-append directory "/" name)
                             `((inputs (left (git ,left) ,@fields)
                                       (right (git ,right))))
                             "`((packages
  (left . ,(input-output in 'left 'packages 'left))
  (right . ,(input-output in 'right 'packages 'right))))"))))
           (plain    (root "plain"))
           (replaced (root "replaced" `(inputs (child (git ,other)))))
           (name     (lambda (root output)
                       (derivation-file-name
                        (evaluate-flake %store root 'packages output)))))
      (list (string=? (name plain 'left) (name replaced 'left))
            (string=? (name plain 'right) (name replaced 'right))
            (child-of (evaluate-flake %store replaced 'packages 'left))))))

(test-equal "an input gets the options that the flake sets on it"
  '("default" "set")
  (with-workspace directory
    (let* ((child (flake! (string-append directory "/child")
                          '((options (variant string "default" "Which")))
                          "`((packages (child . ,(tool \"child\" (option in \
'variant)))))"))
           (root  (lambda (name . fields)
                    (lock!
                     (flake! (string-append directory "/" name)
                             `((inputs (child (git ,child) ,@fields)))
                             "`((packages (child . ,(input-output in 'child \
'packages 'child))))")))))
      (list (built (evaluate-flake %store (root "plain") 'packages 'child))
            (built (evaluate-flake %store
                                   (root "set" '(options (variant "set")))
                                   'packages 'child))))))

(test-equal "the tree of an input is a directory in the store"
  "data"
  (with-workspace directory
    (let ((tree (string-append directory "/tree")))
      (commit! tree '("file" . "data"))
      (built
       (evaluate-flake
        %store
        (lock!
         (flake! (string-append directory "/root")
                 `((inputs (tree (git ,tree) (as source))))
                 "`((packages (sample . ,(tool \"sample\"
  (call-with-input-file (string-append (input-source in 'tree) \"/file\")
    (@ (ice-9 textual-ports) get-string-all))))))"))
        'packages 'sample)))))

(test-equal "the modules of a library input are on the load path"
  '("from the library" "from the flake")
  (with-workspace directory
    (let ((library (string-append directory "/library"))
          (root    (string-append directory "/root")))
      (commit! library
               '(".guix-channel" . "(channel (version 0) (directory \"src\"))")
               '("src/library/words.scm"
                 . "(define-module (library words) #:export (word))
(define word \"from the library\")"))
      (commit! root
               `("flake.scm"
                 . ,(flake-text
                     `((modules "scheme")
                       (inputs (library (git ,library))))
                     "(use-modules (library words) (own words))"
                     "`((packages (theirs . ,(tool \"theirs\" word))
  (mine . ,(tool \"mine\" own-word))))"))
               '("scheme/own/words.scm"
                 . "(define-module (own words) #:export (own-word))
(define own-word \"from the flake\")"))
      (lock! root)
      (list (built (evaluate-flake %store root 'packages 'theirs))
            (built (evaluate-flake %store root 'packages 'mine))))))

;;;
;;; Overrides.
;;;

(define (override-flake overrides)
  ;; 'wrapper' is built on 'original'; 'consumer' uses 'original'; 'direct'
  ;; names 'wrapper' itself.
  (flake-text
   '()
   "(define (text-of package)
  #~(call-with-input-file #$package (@ (ice-9 rdelim) read-line)))"
   "(define original (tool \"original\" \"original\"))"
   "(define wrapper
  (tool \"wrapper\" #~(string-append \"wrapped \" #$(text-of original))))"
   "(define consumer
  (tool \"consumer\" #~(string-append \"uses \" #$(text-of original))))"
   "(define direct
  (tool \"direct\" #~(string-append \"names \" #$(text-of wrapper))))"
   (string-append "`((packages (original . ,original) (wrapper . ,wrapper)
  (consumer . ,consumer) (direct . ,direct))
  (overrides " overrides "))")))

(test-equal "an override replaces a package wherever it is lowered"
  '("uses original"
    "uses wrapped original" "wrapped original" "names wrapped original"
    "wrapped original" #t)
  (with-workspace directory
    (let* ((plain   (string-append directory "/plain"))
           (changed (string-append directory "/changed"))
           (output  (lambda (flake name)
                      (evaluate-flake %store flake 'packages name))))
      (commit! plain `("flake.scm" . ,(override-flake "")))
      (commit! changed
               `("flake.scm"
                 . ,(override-flake
                     "(wrap . ,(override original wrapper))")))
      (list (built (output plain 'consumer))      ;the control
            (built (output changed 'consumer))
            ;; The wrapper's own original stays, however it is reached.
            (built (output changed 'wrapper))
            (built (output changed 'direct))
            (built (output changed 'original))
            ;; There is one wrapper, not one per way to it.
            (->bool
             (member (derivation-file-name (output changed 'wrapper))
                     (map derivation-input-path
                          (derivation-inputs
                           (output changed 'consumer)))))))))

;;;
;;; Libraries and overrides in a system.
;;;

(define (system-flake-text library overrides)
  "Return the text of a flake whose 'systems' output 'box' uses the service
type that the library input LIBRARY defines, with OVERRIDES, an s-expression
for the 'overrides' output."
  ;; The gexp-bearing definitions are a plain string, inserted with ~a: a
  ;; '#~(' written inside the format string would be read by 'format' as its
  ;; '~(' case-conversion directive and mangled.
  (define definitions
    "  (define (text-of package)
    #~(call-with-input-file #$package (@ (ice-9 rdelim) read-line)))
  (define original (tool \"original\" \"original\"))
  (define wrapper
    (tool \"wrapper\" #~(string-append \"wrapped \" #$(text-of original))))
  ;; A minimal system: a trivial kernel and no base packages or services, so
  ;; lowering it does not pull in the whole world.  The library's service is
  ;; what puts a package in the system profile.
  (define box
    (operating-system
      (host-name \"box\")
      (timezone \"Europe/Paris\")
      (locale \"en_US.UTF-8\")
      (kernel (tool \"kernel\" \"kernel\"))
      (bootloader (bootloader-configuration
                    (bootloader grub-bootloader)
                    (targets (list \"/dev/sdX\"))))
      (file-systems (list (file-system
                            (device (file-system-label \"root\"))
                            (mount-point \"/\")
                            (type \"ext4\"))))
      (packages '())
      (services (list (library-service original)))))
  `((systems (box . ,box))
    (packages (original . ,original) (wrapper . ,wrapper))")
  (format #f "(flake (format 1)
 (inputs (library (git ~s) (as library)))
 (outputs (lambda (in)
  (use-modules (gnu) (library svc))
~a
~a
~a
    (overrides ~a)))))"
          library %modules %tool definitions overrides))

(define (library-with-service directory)
  "Make DIRECTORY a library whose module (library svc) exports a service type
that adds a package to the system profile, and return DIRECTORY."
  (commit! directory
           '(".guix-channel" . "(channel (version 0) (directory \"src\"))")
           '("src/library/svc.scm"
             . "(define-module (library svc)
  #:use-module (gnu services)
  #:use-module (gnu system)
  #:export (library-service-type library-service))
(define library-service-type
  (service-type
    (name 'library-svc)
    (extensions (list (service-extension profile-service-type list)))
    (default-value '())
    (description \"A service type from a library.\")))
(define (library-service package)
  (service library-service-type package))"))
  directory)

(define (derivation-closure drv)
  "Return the file names of DRV and every derivation in its input closure."
  (let loop ((pending (list drv)) (seen '()))
    (match pending
      (() seen)
      ((drv . rest)
       (let ((name (derivation-file-name drv)))
         (if (member name seen)
             (loop rest seen)
             (loop (append (map derivation-input-derivation
                                (derivation-inputs drv))
                           rest)
                   (cons name seen))))))))

(define (system-flake! directory library overrides)
  "Make DIRECTORY a locked checkout whose flake.scm is the system flake that
uses the library LIBRARY with OVERRIDES, a list of (override ORIGINAL
REPLACEMENT) forms; return DIRECTORY."
  ;; The 'overrides' output is an alist whose entries are (name . (override
  ;; ...)), evaluated by the evaluator where 'original', 'wrapper' and the
  ;; 'override' constructor are bound; so they are written as quasiquotes.
  (let ((entries (string-join
                  (map (lambda (form index)
                         (format #f "(o~a . ,(override ~a ~a))"
                                 index (cadr form) (caddr form)))
                       overrides (iota (length overrides)))
                  " ")))
    (commit! directory
             `("flake.scm" . ,(system-flake-text library entries)))
    (lock! directory)))

(define (system-derivation directory)
  "Return the system derivation of the flake in DIRECTORY, through 'guix
system build --derivation' (the command path), which lowers the system without
fetching the sources of its packages."
  (match (evaluate-flake-command %store directory 'system '(systems) 'box
                                 '("build" "--no-grafts"))
    ((name) (read-derivation-from-file name))))

(test-equal "a service type from a library is used in a system"
  '(#t #t)
  (with-workspace directory
    (let* ((library (library-with-service (string-append directory "/library")))
           (root    (system-flake! (string-append directory "/root")
                                   library '()))
           (system (system-derivation root))
           (original (evaluate-flake %store root 'packages 'original))
           (closure (derivation-closure system)))
      (list (derivation? system)
            ;; The package the library's service adds is in the system's
            ;; closure: the service type from the library is used.
            (->bool (member (derivation-file-name original) closure))))))

(test-equal "an override changes the system's closure, copying no package"
  '(#t #t #t #t)
  (with-workspace directory
    (let* ((library (library-with-service (string-append directory "/library")))
           (plain   (system-flake! (string-append directory "/plain")
                                   library '()))
           (changed (system-flake! (string-append directory "/changed")
                                   library '((override original wrapper))))
           (plain-system   (system-derivation plain))
           (changed-system (system-derivation changed))
           (changed-original (evaluate-flake %store changed 'packages 'original))
           (changed-wrapper  (evaluate-flake %store changed 'packages 'wrapper))
           (plain-closure   (derivation-closure plain-system))
           (changed-closure (derivation-closure changed-system)))
      (list
       ;; The override changes the system's derivation (its closure).
       (not (string=? (derivation-file-name plain-system)
                      (derivation-file-name changed-system)))
       ;; The replacement enters the system's closure: the wrapper is there
       ;; with the override and not without it.
       (and (->bool (member (derivation-file-name changed-wrapper)
                            changed-closure))
            (not (member (derivation-file-name changed-wrapper)
                         plain-closure)))
       ;; No package object is copied: the original, lowered under the
       ;; override even by name, is the replacement's derivation — the
       ;; mapping is consulted when a package becomes a derivation, not
       ;; rewritten ahead of time.
       (string=? (derivation-file-name changed-original)
                 (derivation-file-name changed-wrapper))
       ;; There is one wrapper derivation in the closure, not one per use.
       (= 1 (length (filter (lambda (name)
                              (string=? name
                                        (derivation-file-name changed-wrapper)))
                            changed-closure)))))))

;;;
;;; The Guix that evaluates.
;;;

(define %stand-ins (make-hash-table))

(define (stand-in-guix version)
  "Return a store directory that stands for the Guix built from the commit
VERSION, as 'guix time-machine' would have it: its 'bin/guix' is the Guix
under test, and says it is VERSION."
  (or (hash-ref %stand-ins version)
      (call-with-temporary-directory
       (lambda (directory)
         (let ((guix (string-append directory "/bin/guix")))
           (mkdir-p (dirname guix))
           (call-with-output-file guix
             (lambda (port)
               (format port "#!~a --no-auto-compile~%!#~%"
                       (@ (guix config) %guile))
               (write `(begin
                         (set! %load-path
                               (append ',%load-path %load-path))
                         (set! %load-compiled-path
                               (append ',%load-compiled-path
                                       %load-compiled-path))
                         (module-set! (resolve-module '(guix config))
                                      '%guix-version ,version)
                         (apply (@ (guix ui) guix-main) (command-line)))
                      port)))
           (chmod guix #o755)
           (let ((item (add-to-store %store
                                     (string-append "stand-in-"
                                                    (string-take version 7))
                                     #t "sha256" directory)))
             (hash-set! %stand-ins version item)
             item))))))

(define (call-with-stand-ins proc)
  "Call PROC with a procedure that returns the lists of channels that were
to be built, while a stand-in takes the place of each."
  (let ((asked '()))
    (parameterize ((%locked-guix-directory
                    (lambda (store channels)
                      (set! asked (cons channels asked))
                      (stand-in-guix (channel-commit (first channels))))))
      (proc (lambda () (reverse asked))))))

(define (channel-summary channel)
  (list (channel-name channel) (channel-url channel)
        (channel-commit channel)))

(test-assert "the input named 'guix' is built, and it evaluates the flake"
  (with-workspace directory
    (let* ((guix    (string-append directory "/guix"))
           (library (string-append directory "/library"))
           (commit  (commit! guix
                             '(".guix-channel" . "(channel (version 0))")))
           (other   (commit! library
                             '(".guix-channel" . "(channel (version 0))")))
           (project (lock!
                     (flake! (string-append directory "/project")
                             `((inputs (guix (git ,guix))
                                       (library (git ,library))))
                             "`((packages (sample . ,(tool \"sample\" \
\"text\"))))"))))
      (call-with-stand-ins
       (lambda (asked)
         (and (string=? "text"
                        (built (evaluate-flake %store project
                                               'packages 'sample)))
              ;; What was to be built: that commit of Guix, with the
              ;; library as a channel next to it.
              (equal? `(((guix ,guix ,commit) (library ,library ,other)))
                      (map (lambda (channels)
                             (map channel-summary channels))
                           (asked)))))))))

(test-assert "a Guix that is not the pinned commit is refused"
  (with-workspace directory
    (let* ((guix    (string-append directory "/guix"))
           (commit  (commit! guix
                             '(".guix-channel" . "(channel (version 0))")))
           (project (lock!
                     (flake! (string-append directory "/project")
                             `((inputs (guix (git ,guix))))
                             "`((packages (sample . ,(tool \"sample\" \
\"text\"))))"))))
      (parameterize ((%locked-guix-directory
                      (lambda (store channels)
                        (stand-in-guix (make-string 40 #\0)))))
        (raises? (evaluate-flake %store project 'packages 'sample))))))

(test-equal "a pinned input is evaluated by its own Guix"
  '(#t #t)
  (with-workspace directory
    (let* ((guix  (string-append directory "/guix"))
           (old   (commit! guix
                           '(".guix-channel" . "(channel (version 0))")))
           (child (lock!
                   (flake! (string-append directory "/child")
                           `((inputs (guix (git ,guix))))
                           "`((packages (child . ,(tool \"child\" \
\"text\"))))")))
           (new   (commit! guix '("later" . "x")))
           (root  (lambda (name . fields)
                    (lock!
                     (flake! (string-append directory "/" name)
                             `((inputs (guix (git ,guix))
                                       (child (git ,child) ,@fields)))
                             "`((packages (child . ,(input-output in 'child \
'packages 'child))))"))))
           (commits (lambda (root)
                      ;; The commits of Guix that were to be built, for the
                      ;; flake and then for its input.
                      (call-with-stand-ins
                       (lambda (asked)
                         (evaluate-flake %store root 'packages 'child)
                         (map (lambda (channels)
                                (channel-commit (first channels)))
                              (asked)))))))
      (list (equal? (list new old) (commits (root "pinned" '(pinned))))
            ;; By default the input follows the flake's Guix.
            (equal? (list new new) (commits (root "shared")))))))

(define (record-predicate-works? object module predicate)
  ;; Exercise the public dispatch predicate, through the compiled evaluator.
  ;; These are record lookups, not lowering tests: no image is built.
  ((@ (guix flakes evaluator) record-object?) object module predicate))

(test-assert "the operating-system predicate is resolved from its module"
  (record-predicate-works?
   (module-ref (resolve-module '(gnu system images hurd))
               'hurd64-barebones-os)
   '(gnu system) 'operating-system?))

(test-assert "the image predicate is resolved from its module"
  (record-predicate-works?
   (module-ref (resolve-module '(gnu system images hurd))
               'hurd64-barebones-qcow2-image)
   '(gnu image) 'image?))

(test-assert "the home-environment predicate is resolved from its module"
  (record-predicate-works?
   (eval '(home-environment) (resolve-module '(gnu home)))
   '(gnu home) 'home-environment?))

(test-equal "handle cache validation rejects malformed propagated inputs"
  (list #t #f #f #f #f #f)
  (let ((valid (module-ref (resolve-module (quote (guix flakes evaluate)))
                           (quote handle-answer-derivations)))
        (answer (lambda (inputs)
                  `(output+base packages child
                                "/gnu/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-child.drv"
                                "/gnu/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-child.drv"
                                ()
                                ((propagated-inputs . ,inputs)))))
        (good (quote (("dep" "selected" "base" () "out")))))
    (list (not (not (valid (answer good))))
          (not (not (valid (answer (quote (("dep" "selected" "base" () #f)))))))
          (not (not (valid (answer (quote (("dep" "selected" "base" (("bad" "out")) "out")))))))
          (not (not (valid (answer (quote (("dep" #f #f () "out")))))))
          (not (not (valid (answer (quote (("dep" "selected" "base" () "out") . bad))))))
          (not (not (valid (quote (output+base packages child "selected" "base" #f
                                             ((propagated-inputs . ()))))))))))


(define (same-consumer-base? plain grafted)
  "Whether GRAFTED applies a graft directly to the unchanged PLAIN base."
  (->bool (member (derivation-file-name plain)
                  (map derivation-input-path (derivation-inputs grafted)))))

(define (call-with-output-handle-graft-fixture proc)
  "Call PROC with a handle whose replaceable dependency has a lib output."
  (with-workspace directory
    (let ((input (string-append directory "/output-input"))
          (root (string-append directory "/output-root")))
      (flake! input '()
              "(define (tool-with-lib name text)
  (package
    (inherit (tool name text))
    (outputs '(\"out\" \"lib\"))
    (arguments
     (substitute-keyword-arguments (package-arguments (tool name text))
       ((#:builder builder)
        #~(begin
            (call-with-output-file #$output
              (lambda (port) (display #$text port)))
            (call-with-output-file #$output:lib
              (lambda (port) (display #$text port)))))))))
(define original (tool-with-lib \"output-original\" \"original\"))
(define replacement-package
  (tool-with-lib \"output-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))"
              "`((packages (dependency . ,dependency)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! root `((inputs (input (git ,input))))
              "(define dependency
  (input-output in 'input 'packages 'dependency))
(define consumer
  (tool \"output-consumer\" #~(string-append #$dependency:lib \"/consumer\")
  #:inputs (list dependency)))"
              "`((packages (consumer . ,consumer)))")
      (lock! root)
      (proc root
            (evaluate-flake %store input 'packages 'original #:graft? #f)
            (evaluate-flake %store input 'packages 'replacement #:graft? #f)))))

(test-equal "a handle graft covers a consumer's non-default output"
  (list #t #t)
  (call-with-output-handle-graft-fixture
   (lambda (root original replacement-drv)
     (let* ((plain (evaluate-flake %store root 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store root 'packages 'consumer
                                     #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original) (origin-output "lib")
                            (replacement replacement-drv)
                            (replacement-output "lib")))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; The grafted output is not realised; inspect its derivation inputs.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name replacement-drv) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(define (call-with-nested-handle-graft-fixture proc)
  "Call PROC with a handle below a package in the consuming flake."
  (with-workspace directory
    (let ((input (string-append directory "/nested-input"))
          (root (string-append directory "/nested-root")))
      (flake! input '()
              "(define original (tool \"nested-original\" \"original\"))
(define replacement-package (tool \"nested-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))"
              "`((packages (dependency . ,dependency)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! root `((inputs (input (git ,input))))
              "(define dependency
  (input-output in 'input 'packages 'dependency))
(define intermediate
  (tool \"nested-intermediate\" #~(string-append #$dependency \"/intermediate\")
  #:inputs (list dependency)))
(define consumer
  (tool \"nested-consumer\" #~(string-append #$intermediate \"/consumer\")
  #:inputs (list intermediate)))"
              "`((packages (intermediate . ,intermediate)
                           (consumer . ,consumer)))")
      (lock! root)
      (proc root
            (evaluate-flake %store input 'packages 'original #:graft? #f)
            (evaluate-flake %store input 'packages 'replacement #:graft? #f)))))

(test-equal "a handle below a same-flake package contributes its grafts"
  (list #t #t)
  (call-with-nested-handle-graft-fixture
   (lambda (root original replacement-drv)
     (let* ((plain (evaluate-flake %store root 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store root 'packages 'consumer
                                     #:graft? #t))
            (intermediate-plain
             (evaluate-flake %store root 'packages 'intermediate #:graft? #f))
            (intermediate-grafted
             (evaluate-flake %store root 'packages 'intermediate #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; The applicable dependency is already a grafted intermediate.  The
       ;; replacement derivation itself need not be a direct consumer input.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name intermediate-grafted) inputs)
                  (not (string=? (derivation-file-name intermediate-plain)
                                 (derivation-file-name intermediate-grafted)))
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(define (call-with-three-flake-fixture proc)
  "Call PROC with C's original/replacement derivations and A's consumer."
  (with-workspace directory
    (let ((c (string-append directory "/c"))
          (b (string-append directory "/b"))
          (a (string-append directory "/a")))
      (flake! c '()
              "(define original (tool \"chain-original\" \"original\"))
(define replacement-package (tool \"chain-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))"
              "`((packages (dependency . ,dependency)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! b `((inputs (c (git ,c))))
              "(define dependency
  (input-output in 'c 'packages 'dependency))
(define provided
  (tool \"chain-provided\" #~(string-append #$dependency \"/provided\")
  #:inputs (list dependency)))"
              "`((packages (provided . ,provided)))")
      (lock! b)
      (flake! a `((inputs (b (git ,b))))
              "(define provided
  (input-output in 'b 'packages 'provided))
(define consumer
  (tool \"chain-consumer\" #~(string-append #$provided \"/consumer\")
  #:inputs (list provided)))"
              "`((packages (consumer . ,consumer)))")
      (lock! a)
      (proc a
            (evaluate-flake %store c 'packages 'original #:graft? #f)
            (evaluate-flake %store c 'packages 'replacement #:graft? #f)))))

(test-equal "a chain of flakes retains the deepest input's replacement"
  (list #t #t)
  (call-with-three-flake-fixture
   (lambda (a original replacement-drv)
     (let* ((plain (evaluate-flake %store a 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store a 'packages 'consumer
                                     #:graft? #t))
            (provided-grafted
             (evaluate-flake %store (string-append (dirname a) "/b")
                             'packages 'provided #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; Cumulative grafting applies the replacement to B's provided
       ;; package; the replacement need not be a direct input of A's result.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name provided-grafted) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(define (call-with-replaced-handle-fixture proc)
  "Call PROC with A's consumer of B's handle to C's replaced package."
  (with-workspace directory
    (let ((c (string-append directory "/replaced-c"))
          (b (string-append directory "/replaced-b"))
          (a (string-append directory "/replaced-a")))
      (flake! c '()
              "(define original (tool \"handled-original\" \"original\"))
(define replacement-package
  (tool \"handled-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))"
              "`((packages (dependency . ,dependency)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! b `((inputs (c (git ,c))))
              "(define dependency
  (input-output in 'c 'packages 'dependency))
(define provided
  (tool \"handled-provided\" #~(string-append #$dependency \"/provided\")
  #:inputs (list dependency)))"
              "`((packages (provided . ,provided)))")
      (lock! b)
      (flake! a `((inputs (b (git ,b))))
              "(define provided
  (input-output in 'b 'packages 'provided))
(define consumer
  (tool \"handled-consumer\" #~(string-append #$provided \"/consumer\")
  #:inputs (list provided)))"
              "`((packages (consumer . ,consumer)))")
      (lock! a)
      (proc a b
            (evaluate-flake %store c 'packages 'original #:graft? #f)
            (evaluate-flake %store c 'packages 'replacement #:graft? #f)))))

(test-equal "a handle retains its package's ordinary replacement graft"
  (list #t #t)
  (call-with-replaced-handle-fixture
   (lambda (a b original replacement-drv)
     (let* ((plain (evaluate-flake %store a 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store a 'packages 'consumer
                                     #:graft? #t))
            (provided-grafted
             (evaluate-flake %store b 'packages 'provided #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; C's ordinary replacement must be serialized through B's handle to
       ;; A; the applicable cumulative dependency is B's grafted provided.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name provided-grafted) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(define (call-with-package-output-handle-fixture proc)
  "Call PROC with a replacement below a handle used as a lib package input."
  (with-workspace directory
    (let ((input (string-append directory "/package-output-input"))
          (root (string-append directory "/package-output-root")))
      (flake! input '()
              "(define original
  (package
    (inherit (tool \"package-output-original\" \"original\"))
    (outputs '(\"out\" \"lib\"))
    (arguments
     (substitute-keyword-arguments
      (package-arguments (tool \"package-output-original\" \"original\"))
      ((#:builder builder)
       #~(begin
           (call-with-output-file #$output
             (lambda (port) (display \"original\" port)))
           (call-with-output-file #$output:lib
             (lambda (port) (display \"original\" port)))))))))
(define replacement-package
  (package
    (inherit (tool \"package-output-replacement\" \"replacement\"))
    (outputs '(\"out\" \"lib\"))
    (arguments
     (substitute-keyword-arguments
      (package-arguments (tool \"package-output-replacement\" \"replacement\"))
      ((#:builder builder)
       #~(begin
           (call-with-output-file #$output
             (lambda (port) (display \"replacement\" port)))
           (call-with-output-file #$output:lib
             (lambda (port) (display \"replacement\" port)))))))))
(define dependency
  (package (inherit original) (replacement replacement-package)))"
              "`((packages (dependency . ,dependency)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! root `((inputs (input (git ,input))))
              "(define dependency
  (input-output in 'input 'packages 'dependency))
(define consumer
  (tool \"package-output-consumer\"
  #~(string-append #$dependency:lib \"/consumer\")
  #:inputs (list (list \"handled\" dependency \"lib\"))))"
              "`((packages (consumer . ,consumer)))")
      (lock! root)
      (proc root
            (evaluate-flake %store input 'packages 'original #:graft? #f)
            (evaluate-flake %store input 'packages 'replacement #:graft? #f)))))

(test-equal "a package input tuple retains its handle graft outputs"
  (list #t #t)
  (call-with-package-output-handle-fixture
   (lambda (root original replacement-drv)
     (let* ((plain (evaluate-flake %store root 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store root 'packages 'consumer
                                     #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original) (origin-output "lib")
                            (replacement replacement-drv)
                            (replacement-output "lib")))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; expand-input gives this explicit (LABEL HANDLE OUTPUT) tuple its
       ;; own output.  The graft must retain it for origin and replacement.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name replacement-drv) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(define (call-with-deep-output-handle-fixture proc)
  "Call PROC with a lib replacement below a handled package's local input."
  (with-workspace directory
    (let ((b (string-append directory "/deep-output-b"))
          (a (string-append directory "/deep-output-a")))
      (flake! b '()
              "(define (two-output-tool name text)
  (package
    (inherit (tool name text))
    (outputs '(\"out\" \"lib\"))
    (arguments
     (substitute-keyword-arguments (package-arguments (tool name text))
       ((#:builder builder)
        #~(begin
            (call-with-output-file #$output
              (lambda (port) (display #$text port)))
            (call-with-output-file #$output:lib
              (lambda (port) (display #$text port)))))))))
(define original (two-output-tool \"deep-original\" \"original\"))
(define replacement-package
  (two-output-tool \"deep-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))
(define provided
  (tool \"deep-provided\" #~(string-append #$dependency:lib \"/provided\")
  #:inputs (list (list \"dependency\" dependency \"lib\"))))"
              "`((packages (provided . ,provided)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! a `((inputs (b (git ,b))))
              "(define provided
  (input-output in 'b 'packages 'provided))
(define consumer
  (tool \"deep-consumer\" #~(string-append #$provided \"/consumer\")
  #:inputs (list provided)))"
              "`((packages (consumer . ,consumer)))")
      (lock! b)
      (lock! a)
      (proc a b
            (evaluate-flake %store b 'packages 'original #:graft? #f)
            (evaluate-flake %store b 'packages 'replacement #:graft? #f)))))

(test-equal "a handle preserves a deep graft's own outputs"
  (list #t #t #t)
  (call-with-deep-output-handle-fixture
   (lambda (a b original replacement-drv)
     (let* ((plain (evaluate-flake %store a 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store a 'packages 'consumer
                                     #:graft? #t))
            (provided-grafted
             (evaluate-flake %store b 'packages 'provided #:graft? #t))
            (original-lib (derivation->output-path original "lib"))
            (original-out (derivation->output-path original "out"))
            (replacement-lib (derivation->output-path replacement-drv "lib"))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original) (origin-output "lib")
                            (replacement replacement-drv)
                            (replacement-output "lib")))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; P's ordinary dependency D contributes a lib graft, while A refers
       ;; to P's out.  The deep graft must not be rewritten to D's out.  The
       ;; third value proves the fixture has distinct output store paths.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name provided-grafted) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted)))
             (and (not (string=? original-lib original-out))
                  (string? replacement-lib)))))))

(define (call-with-local-replacement-handle-fixture proc)
  "Call PROC with B's provided package depending on a local replacement."
  (with-workspace directory
    (let ((b (string-append directory "/local-b"))
          (a (string-append directory "/local-a")))
      (flake! b '()
              "(define original (tool \"local-original\" \"original\"))
(define replacement-package
  (tool \"local-replacement\" \"replacement\"))
(define dependency
  (package (inherit original) (replacement replacement-package)))
(define provided
  (tool \"local-provided\" #~(string-append #$dependency \"/provided\")
  #:inputs (list dependency)))"
              "`((packages (provided . ,provided)
                           (original . ,original)
                           (replacement . ,replacement-package)))")
      (flake! a `((inputs (b (git ,b))))
              "(define provided
  (input-output in 'b 'packages 'provided))
(define consumer
  (tool \"local-consumer\" #~(string-append #$provided \"/consumer\")
  #:inputs (list provided)))"
              "`((packages (consumer . ,consumer)))")
      (lock! b)
      (lock! a)
      (proc a b
            (evaluate-flake %store b 'packages 'original #:graft? #f)
            (evaluate-flake %store b 'packages 'replacement #:graft? #f)))))

(test-equal "a handle retains replacements below its ordinary package inputs"
  (list #t #t)
  (call-with-local-replacement-handle-fixture
   (lambda (a b original replacement-drv)
     (let* ((plain (evaluate-flake %store a 'packages 'consumer
                                   #:graft? #f))
            (grafted (evaluate-flake %store a 'packages 'consumer
                                     #:graft? #t))
            (provided-grafted
             (evaluate-flake %store b 'packages 'provided #:graft? #t))
            (inputs (map derivation-input-path (derivation-inputs grafted)))
            (expected
             (graft-derivation %store plain
               (list (graft (origin original)
                            (replacement replacement-drv)))
               #:guile (package-derivation %store
                         ((module-ref (resolve-module '(guix packages))
                                      'guile-for-grafts))
                         #:graft? #f))))
       ;; B has no input flake: its replacement is below an ordinary local
       ;; package dependency, not a package reached through another handle.
       (list (same-consumer-base? plain grafted)
             (and (member (derivation-file-name provided-grafted) inputs)
                  (string=? (derivation-file-name expected)
                            (derivation-file-name grafted))))))))

(test-equal "a plain package's input-addressed derivation is unchanged by the hook"
  #t
  (let* ((package (local-package
                   "(define plain (tool \"plain-hook\" \"plain\"))"
                   'plain))
         (before (package-derivation %store package #:graft? #f))
         (hook (lambda (package bag)
                 (with-monad %store-monad (return '())))))
    (let ((hook-variable (module-variable (resolve-module '(guix packages))
                                          'extra-package-grafts)))
      (and hook-variable
           (with-store store
             (let ((after (parameterize (((variable-ref hook-variable) hook))
                            (package-derivation store package #:graft? #f))))
               (string=? (derivation-file-name before)
                         (derivation-file-name after))))))))


(test-end "flake-eval")
