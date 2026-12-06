;;; goonix: the flake grid: input kinds x repository states x overrides x
;;; action, generated pairwise.  Table-driven: one fixture builder, one
;;; expectation procedure, and the case list (work/flake-regressions).
;;;
;;; Expectations come from the stated rules (lock.scm, resolve.scm, the
;;; docs and the fixes' messages), not from what the code happens to do.
;;; Cases are selected with GRID_CASES=F005,F010,... for focused runs.
;;; A case is not evidence for a fix until its parent/fix logs show it
;;; failing at the parent and passing at the fix.

(define-module (test-flake-grid)
  #:use-module (guix flakes lock)
  #:use-module (guix flakes resolve)
  #:use-module (guix flakes checkout)
  #:use-module (guix flakes evaluate)
  #:use-module (guix flakes support)
  #:use-module ((guix git) #:select (%repository-cache-directory))
  #:use-module ((guix pure-eval) #:select (pure-eval-supported?))
  #:use-module (guix store)
  #:use-module (guix derivations)
  #:use-module (guix packages)
  #:use-module ((guix scripts shell) #:select (guix-shell))
  #:use-module (guix tests)
  #:use-module (guix tests git)
  #:use-module ((guix utils) #:select (call-with-temporary-directory
                                       string-replace-substring))
  #:use-module ((guix diagnostics)
                #:select (formatted-message?
                          formatted-message-string
                          formatted-message-arguments))
  #:use-module ((guix build utils)
                #:select (mkdir-p with-directory-excursion
                          delete-file-recursively))
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:use-module (srfi srfi-34)
  #:use-module (srfi srfi-64))

(test-begin "flake-grid")

(define %store (open-connection-for-tests))

(unless (pure-eval-supported?)
  (test-skip 100))

;;;
;;; Helpers (as tests/flakes.scm).
;;;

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
  "Use a fresh directory and a fresh Git checkout cache for one fixture."
  (set! %counter (+ 1 %counter))
  (let ((directory (string-append (getcwd) "/t-flake-grid-"
                                  (number->string (getpid)) "-"
                                  (number->string %counter))))
    (dynamic-wind
      (lambda () (mkdir-p directory))
      (lambda ()
        (let ((cache-home (getenv "XDG_CACHE_HOME")))
          (dynamic-wind
            (lambda ()
              (setenv "XDG_CACHE_HOME"
                      (string-append directory "/xdg-cache")))
            (lambda ()
              (parameterize ((%repository-cache-directory
                              (string-append directory "/checkouts")))
                (proc directory)))
            (lambda ()
              (if cache-home
                  (setenv "XDG_CACHE_HOME" cache-home)
                  (unsetenv "XDG_CACHE_HOME"))))))
      (lambda () (delete-file-recursively directory)))))

(define-syntax-rule (with-workspace directory body ...)
  (call-with-workspace (lambda (directory) body ...)))

(define-syntax-rule (raises? body ...)
  (guard (condition (#t #t))
    body ...
    #f))

(define %filter
  ;; An optional comma-separated list of fixture ids (F005) or focused
  ;; cases (G2,G4,G5,G9,G11), for a cheap local run.
  (let ((value (getenv "GRID_CASES")))
    (and value (string-split value #\,))))

(define (selected-fixtures?)
  (or (not %filter)
      (any (lambda (id) (string-prefix? "F" id)) %filter)))

(define-syntax-rule (focused-case id expression)
  (when (or (not %filter) (member id %filter))
    (test-assert id expression)))

;;;
;;; The fixture builder.
;;;
;;; make-input DIRECTORY KIND -> a repository (or plain directory) whose
;;; tree is a flake with one trivial package and one shell, and returns its
;;; path.  The package writes a marker so that 'guix build' can check it.

(define %tool
  "(package
    (name \"grid-tool\") (version \"0\") (source #f)
    (build-system trivial-build-system)
    (arguments
     (list #:guile %bootstrap-guile
           #:builder
           #~(begin
               (mkdir #$output)
               (call-with-output-file (string-append #$output \"/marker\")
                 (lambda (port) (display \"grid\" port))))))
    (home-page #f) (synopsis #f) (description #f) (license #f))")

(define (input-flake-text)
  (format #f "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial)
               (gnu packages bootstrap))
  `((packages (default . ,~a))
    (shells (default . ,(shell (packages (list ~a)))))))))"
          %tool %tool))

(define (make-input directory)
  "Make DIRECTORY a git repository holding a flake with one package and
one shell, and return the commit."
  (let ((commit (commit! directory `("flake.scm" . ,(input-flake-text)))))
    ;; A tag for the refinement axis; the default branch is already there.
    (git directory "tag" "v1")
    commit))

;;;
;;; The consumer flake: one input named 'dep', used as a flake.
;;;

(define (consumer-text kind ref mode as path commit)
  (let* ((source (if (eq? kind 'git)
                     `(git ,path)
                     `(local ,path)))
         (refinement (match ref
                       ('none '())
                       ('branch `((branch "master")))
                       ('tag `((tag "v1")))
                       ('commit `((commit ,commit)))))
         (worktree (if (eq? mode 'worktree) '((worktree)) '()))
         (as-clause (if (eq? as 'auto) '() `((as ,as))))
         ;; Join the clauses, omitting the empty ones: an empty '()' in the
         ;; inputs would be read as a field and refused.
         (clauses (append refinement worktree as-clause))
         ;; How the consumer uses the input: input-output only works on a
         ;; flake input; a library or source input is used by its tree,
         ;; which is a store directory, not a package.  A source/library
         ;; consumer reads the tree's marker through a computed-file.
         (use (if (memq as '(library source))
                  `(computed-file
                    "grid-consumer"
                    #~(begin
                        (call-with-output-file #$output
                          (lambda (port)
                            (display
                             (if (file-exists?
                                  (string-append #$(input-source in 'dep)
                                                 "/flake.scm"))
                                 "grid" "missing")
                             port)))
                        #t))
                  `(input-output in 'dep 'packages 'default))))
    (format #f "(flake (format 1)
 (inputs (dep ~s~{ ~s~}))
 (outputs (lambda (in)
  ~a
  `((packages (default . ,~s))))))"
            source clauses
            (if (memq as '(library source))
                "(use-modules (guix gexp))"
                "")
            use)))

;;;
;;; Repository layouts, applied to the input's repository.
;;;

(define (apply-layout! directory layout)
  (match layout
    ('root #t)
    ('subdir
     ;; The flake is in a subdirectory of its repository: move it down one
     ;; level and commit.
     (let ((sub (string-append directory "/sub")))
       (mkdir-p sub)
       (rename-file (string-append directory "/flake.scm")
                    (string-append sub "/flake.scm"))
       (git directory "add" "-A")
       (git directory "-c" "user.name=mock" "-c" "user.email=mock@localhost"
            "commit" "-q" "-m" "move into a subdirectory")))
    ('input-subdir
     ;; The input is in a subdirectory of its repository, as subdir.
     (let ((sub (string-append directory "/sub")))
       (mkdir-p sub)
       (rename-file (string-append directory "/flake.scm")
                    (string-append sub "/flake.scm"))
       (git directory "add" "-A")
       (git directory "-c" "user.name=mock" "-c" "user.email=mock@localhost"
            "commit" "-q" "-m" "input in a subdirectory")))
    ('linked-worktree
     ;; A linked git worktree: .git is a FILE pointing at the real one.
     (let ((main (string-append directory "-main"))
           (wt   (string-append directory "-wt")))
       ;; MAIN is a clone of the input's repository; add a worktree at WT,
       ;; then move WT into place.
       (git (dirname directory) "clone" "-q"
            (string-append "file://" directory) main)
       (git main "worktree" "add" "-f" wt "master")
       (delete-file-recursively directory)
       (rename-file wt directory)))
    ('detached
     (git directory "checkout" "-q" "--detach" "HEAD"))
    ('shallow
     ;; A shallow clone of the repository at DIRECTORY's place: replace the
     ;; directory by a depth-1 clone.
     (let ((origin (string-append directory "-origin")))
       (rename-file directory origin)
       (git origin "clone" "-q" "--depth" "1"
            (string-append "file://" origin) directory)))))

;;;
;;; Repository states, applied to the input's repository.
;;;

(define (apply-state! directory state locked-commit layout)
  "Apply repository STATE to the input at DIRECTORY, whose flake lives at the
place LAYOUT puts it."
  (define flake-file
    (if (memq layout '(subdir input-subdir))
        (string-append directory "/sub/flake.scm")
        (string-append directory "/flake.scm")))
  (match state
    ('normal #t)
    ('stale
     (commit! directory '("newer" . "newer")))
    ('unborn
     (git directory "symbolic-ref" "HEAD" "refs/heads/does-not-exist"))
    ('no-commit
     ;; A fresh repository with no commit: remove the objects and HEAD.
     (delete-file-recursively (string-append directory "/.git"))
     (git directory "init" "-q"))
    ('missing-commit
     ;; Point the lock at a commit the repository does not have: handled by
     ;; the caller writing a bogus commit into guix.lock.
     #t)
    ('not-git
     (delete-file-recursively (string-append directory "/.git")))
    ('dirty
     ;; An uncommitted change to a tracked file, which stays a valid flake
     ;; (a work tree uses it as-is; a committed tree ignores it).  Read the
     ;; text before opening the file for writing, or it is truncated first.
     (let ((text (contents flake-file)))
       (call-with-output-file flake-file
         (lambda (port)
           (display text port)
           (display ";; an uncommitted change\n" port)))))))

;;;
;;; Content variations, applied to the input's tree.
;;;

(define (apply-content! directory content)
  (match content
    ('plain #t)
    ('untracked (write-file (string-append directory "/untracked") "x"))
    ('ignored
     (write-file (string-append directory "/.gitignore") "ignored\n")
     (write-file (string-append directory "/ignored") "x")
     (git directory "add" ".gitignore"))
    ('exec-bit
     (write-file (string-append directory "/run") "#!/bin/sh\necho grid\n")
     (git directory "add" "run")
     (git directory "update-index" "--chmod=+x" "run"))
    ('symlink
     (symlink "flake.scm" (string-append directory "/link")))
    ('space-name
     (write-file (string-append directory "/a name with spaces") "x")))
  ;; Commit the content change so the tree at HEAD carries it.
  (unless (eq? content 'plain)
    (git directory "add" "-A")
    (git directory "-c" "user.name=mock" "-c" "user.email=mock@localhost"
         "commit" "-q" "-m" "content")))

;;;
;;; The expectation procedure: from the axis values, the expected outcome.
;;; Returns 'works, or a string with the error the case must give.

(define (expected kind ref mode as layout state content depth path)
  (cond
   ((and (eq? kind 'local) (memq ref '(branch tag)))
    "a local input cannot have a branch or tag")
   ((and (eq? kind 'local) (eq? ref 'commit) (eq? mode 'worktree))
    "a local worktree input cannot also name a commit")
   ((eq? state 'not-git) "not in a Git checkout")
   ((eq? state 'no-commit) "has no commit yet")
   ((eq? state 'missing-commit) "does not give commit")
   ((and (eq? kind 'git) (memq layout '(subdir input-subdir))
         (memq as '(auto flake library)))
    ;; A git input names a repository, whose flake must be at its root;
    ;; a flake in a subdirectory is not found there, so the tree is only
    ;; a source.  As 'source the same tree is used whole, which works.
    "only a source")
   (else 'works)))

(define (commit-files! directory files)
  (apply commit! directory files))

(define (lock-and-record! directory)
  "Lock DIRECTORY and record its flake and lock in its checkout."
  (lock-flake directory)
  (commit-files! directory
           `(("flake.scm"
              . ,(contents (string-append directory "/flake.scm")))
             ("guix.lock"
              . ,(contents (string-append directory "/guix.lock")))))
  directory)

(define (input-node lock name)
  "The lock node reached by the input NAME of the root flake."
  (let* ((edge (find (lambda (edge) (eq? name (lock-edge-name edge)))
                     (flake-lock-inputs lock))))
    (and edge (flake-lock-node lock (lock-edge-node edge)))))

(define (local-path-lock-text)
  "A parent using a sibling library and a source, both by relative names."
  "(flake (format 1)
 (inputs (lib (local \"../lib\") (as library))
         (data (local \"../data\") (as source)))
 (outputs (lambda (in)
  (use-modules (guix) (guix gexp) (guix build-system trivial)
               (gnu packages bootstrap) (grid library))
  `((packages
     (default . ,(package (name \"grid-relative\") (version \"0\") (source #f)
       (build-system trivial-build-system)
       (arguments (list #:guile %bootstrap-guile #:builder
        #~(call-with-output-file #$output
            (lambda (port) (display #$library-answer port)))))
       (home-page #f) (synopsis #f) (description #f) (license #f))))))))")

(focused-case "G2"
  (with-workspace directory
    (let ((first (string-append directory "/first"))
          (second (string-append directory "/second")))
      (for-each
       (lambda (base)
         (commit! (string-append base "/lib")
                  '(".guix-channel" . "(channel (version 0) (directory \"modules\"))")
                  '("modules/grid/library.scm"
                    . "(define-module (grid library) #:export (library-answer))
(define library-answer \"grid\")"))
         (commit! (string-append base "/data") '("answer" . "grid"))
         (commit! (string-append base "/parent")
                  `("flake.scm" . ,(local-path-lock-text))))
       (list first second))
      (lock-flake (string-append first "/parent"))
      (let ((original (contents (string-append first "/parent/guix.lock"))))
        (lock-and-record! (string-append second "/parent"))
        (and (string=? original
                       (contents (string-append second "/parent/guix.lock")))
             (not (string-contains original directory)))))))

(define (error-text thunk)
  "Return THUNK's diagnostic text, or #f if it does not raise."
  (guard (condition
          ((formatted-message? condition)
           (apply format #f (formatted-message-string condition)
                  (formatted-message-arguments condition)))
          (else (object->string condition)))
    (thunk)
    #f))

;; G1's original fix prints the variables a shell sets.  Keep #f unset in
;; G6's fixture, which tests the later code-paths behavior as well.
(define %search-paths-flake
  "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  `((shells (default . ,(shell (packages '())
     (environment '((\"GRID_SET\" . \"from-the-flake\")
                    (\"GRID_QUOTED\" . \"a \\\"b\\\" $c `d` \\\\e\"))))))))))")
(define %environment-flake
  "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  `((shells (default . ,(shell (packages '())
     (environment '((\"GRID_SET\" . \"from-the-flake\")
                    (\"GRID_QUOTED\" . \"a \\\"b\\\" $c `d` \\\\e\")
                    (\"GRID_DROP\" . #f))))))))))")

(define %caller-environment-flake
  "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  `((shells (default . ,(shell (packages '())
     (environment '((\"GRID_SET\" . \"from-the-flake\")
                    (\"GRID_DROP\" . #f)
                    (\"GRID_KEEP\" . #t))))))))))")

(define (make-flake directory text)
  (commit! directory `("flake.scm" . ,text))
  directory)

(define (make-search-paths-flake directory)
  (make-flake directory %search-paths-flake))

(define (make-environment-flake directory)
  (make-flake directory %environment-flake))

(define (make-caller-environment-flake directory)
  (make-flake directory %caller-environment-flake))

(define (call-with-command-output command proc)
  "Call COMMAND, an exported command procedure, with captured stdout.
A command's successful exit is a return with no extra value; nonzero exits
are errors.  Return PROC applied to the output."
  (call-with-temporary-directory
    (lambda (directory)
      (let ((file (string-append directory "/output")))
        (call-with-output-file file
          (lambda (port)
            (let ((saved (dup 1)))
              (dynamic-wind
                (lambda ()
                  (dup2 (fileno port) 1))
                (lambda ()
                  (parameterize ((current-output-port port))
                    (catch #t
                      (lambda ()
                        (catch 'quit
                          (lambda ()
                            (command))
                          (lambda (key . args)
                            (unless (or (null? args) (zero? (car args)))
                              (apply throw key args)))))
                      (lambda (key . args)
                        (format (current-error-port) "command error: ~s ~s~%"
                                key args)
                        (apply throw key args)))))
                (lambda ()
                  (force-output port)
                  (dup2 saved 1)
                  (close-fdes saved))))))
        (proc (contents file))))))

(define (call-with-caller-environment pairs thunk)
  "Call THUNK with the caller variables in PAIRS, each a name and a string.
Restore the previous environment, including absent variables, afterwards."
  (let ((saved (map (lambda (pair)
                      (cons (car pair) (getenv (car pair))))
                    pairs)))
    (dynamic-wind
      (lambda ()
        (for-each (lambda (pair) (setenv (car pair) (cdr pair))) pairs))
      thunk
      (lambda ()
        (for-each (lambda (pair)
                    (if (cdr pair)
                        (setenv (car pair) (cdr pair))
                        (unsetenv (car pair))))
                  saved)))))

(define-syntax-rule (with-caller-environment pairs body ...)
  (call-with-caller-environment pairs (lambda () body ...)))

(define %shell-variables-command
  "printf '%s|%s|%s|%s' \"${LD_LIBRARY_PATH-unset}\" \"${PYTHONPATH-unset}\" \"${NIX_STORE-unset}\" \"${GRID_DROP-unset}\"")

(define %shell-keep-variables-command
  "printf '%s|%s|%s|%s' \"${LD_LIBRARY_PATH-unset}\" \"${PYTHONPATH-unset}\" \"${NIX_STORE-unset}\" \"${GRID_KEEP-unset}\"")

(define %guile-variables-command
  "printf '%s|%s|%s' \"${GUILE_LOAD_PATH-unset}\" \"${GUILE_LOAD_COMPILED_PATH-unset}\" \"${GUILE_EXTENSIONS_PATH-unset}\"")

(focused-case "G1"
  (with-workspace directory
    (let ((project (make-search-paths-flake
                    (string-append directory "/project"))))
      (with-caller-environment '(("GRID_DROP" . "caller"))
        (call-with-command-output
         (lambda ()
           (guix-shell "--bootstrap" project "--search-paths"))
         (lambda (output)
           (and (string-contains output "export GRID_SET=\"from-the-flake\"")
                (string-contains output "export GRID_QUOTED="))))))))

(focused-case "G6"
  (with-workspace directory
    (let ((project (make-environment-flake
                    (string-append directory "/project"))))
      (format (current-error-port) "G6_INPUT_PATH=~s\nG6_INPUT_FLAKE=~a\n"
              project %environment-flake)
      (with-caller-environment
          '(("LD_LIBRARY_PATH" . "/caller/lib")
            ("PYTHONPATH" . "/caller/python")
            ("NIX_STORE" . "/caller/store")
            ("GRID_DROP" . "caller"))
        (call-with-command-output
         (lambda ()
           (guix-shell "--bootstrap" project "--"
                       "/bin/sh" "-c" %shell-variables-command))
         (lambda (output)
           (format (current-error-port)
                   "G6_CALLER=~s\nG6_COMMAND=~s\nG6_ASSERTION=(string= (string-append \"unset|unset|\" ((@ (guix store) %store-prefix)) \"|unset\") (string-trim-right output char-whitespace?))\nG6_EXPECTED=~s\nG6_OUTPUT=~s\nG6_TRIMMED=~s\n"
                   (list (cons "LD_LIBRARY_PATH" "/caller/lib")
                         (cons "PYTHONPATH" "/caller/python")
                         (cons "NIX_STORE" "/caller/store")
                         (cons "GRID_DROP" "caller"))
                   (list "guix-shell" "--bootstrap" project "--"
                         "/bin/sh" "-c" %shell-variables-command)
                   (string-append "unset|unset|" ((@ (guix store) %store-prefix))
                                  "|unset")
                   output (string-trim-right output char-whitespace?))
           (string= (string-append "unset|unset|" ((@ (guix store) %store-prefix))
                                   "|unset")
                    (string-trim-right output char-whitespace?))))))))

(focused-case "G6-environment-keep"
  (with-workspace directory
    (let ((project (make-caller-environment-flake
                    (string-append directory "/project"))))
      (format (current-error-port) "G6_KEEP_INPUT_PATH=~s\nG6_KEEP_INPUT_FLAKE=~a\n"
              project %caller-environment-flake)
      (with-caller-environment
          '(("GRID_KEEP" . "caller"))
        (call-with-command-output
         (lambda ()
           (guix-shell "--bootstrap" project "--"
                       "/bin/sh" "-c" %shell-keep-variables-command))
         (lambda (output)
           (format (current-error-port)
                   "G6_KEEP_CALLER=~s\nG6_KEEP_COMMAND=~s\nG6_KEEP_ASSERTION=(string= (string-append \"unset|unset|\" ((@ (guix store) %store-prefix)) \"|caller\") (string-trim-right output char-whitespace?))\nG6_KEEP_EXPECTED=~s\nG6_KEEP_OUTPUT=~s\nG6_KEEP_TRIMMED=~s\n"
                   (list (cons "GRID_KEEP" "caller"))
                   (list "guix-shell" "--bootstrap" project "--"
                         "/bin/sh" "-c" %shell-keep-variables-command)
                   (string-append "unset|unset|"
                                  ((@ (guix store) %store-prefix)) "|caller")
                   output (string-trim-right output char-whitespace?))
           (string= (string-append "unset|unset|"
                                   ((@ (guix store) %store-prefix))
                                   "|caller")
                    (string-trim-right output char-whitespace?))))))))

(focused-case "G6-preserve"
  (with-workspace directory
    (let ((project (make-environment-flake
                    (string-append directory "/project"))))
      (with-caller-environment
          '(("LD_LIBRARY_PATH" . "/caller/lib")
            ("PYTHONPATH" . "/caller/python")
            ("NIX_STORE" . "/caller/store")
            ("GRID_DROP" . "caller"))
        (call-with-command-output
         (lambda ()
           (guix-shell "--bootstrap" "-E" "^LD_LIBRARY_PATH$" project "--"
                       "/bin/sh" "-c" %shell-variables-command))
         (lambda (output)
           (string= (string-append "/caller/lib|unset|"
                                   ((@ (guix store) %store-prefix))
                                   "|unset")
                    (string-trim-right output char-whitespace?))))))))

(focused-case "G7"
  (with-workspace directory
    (let ((project (make-caller-environment-flake
                    (string-append directory "/project"))))
      (with-caller-environment
          '(("GUILE_LOAD_PATH" . "/caller/modules")
            ("GUILE_LOAD_COMPILED_PATH" . "/caller/compiled")
            ("GUILE_EXTENSIONS_PATH" . "/caller/extensions"))
        (and
         (call-with-command-output
          (lambda ()
            (guix-shell "--bootstrap" project "--"
                        "/bin/sh" "-c" %guile-variables-command))
          (lambda (output)
            (string= "unset|unset|unset"
                     (string-trim-right output char-whitespace?))))
         (call-with-command-output
          (lambda ()
            (guix-shell "--bootstrap" "-E" "^GUILE_EXTENSIONS_PATH$" project "--"
                        "/bin/sh" "-c" %guile-variables-command))
          (lambda (output)
            (string= "unset|unset|/caller/extensions"
                     (string-trim-right output char-whitespace?)))))))))

(focused-case "G8"
  (with-workspace directory
    (let ((dep (string-append directory "/dep"))
          (project (string-append directory "/project"))
          (missing (make-string 40 #\0)))
      (make-input dep)
      (write-file (string-append project "/flake.scm")
                  (format #f "(flake (format 1)
 (inputs (dep (local ~s)))
 (outputs (lambda (in)
  `((packages (default . ,(input-output in 'dep 'packages 'default)))))))" dep))
      (lock-flake project)
      (let* ((file (string-append project "/guix.lock"))
             (text (contents file))
             (commit (lock-node-commit
                      (input-node (read-flake-lock file) 'dep))))
        (write-file file (string-replace-substring text commit missing))
        (let* ((node (input-node (read-flake-lock file) 'dep))
               (diagnostic (error-text
                            (lambda ()
                              (lock-node-tree node project)))))
          (and diagnostic
               (string-contains diagnostic missing)
               (string-contains diagnostic "guix flake update")
               (string-contains diagnostic "dep")))))))

(focused-case "G10"
  (with-workspace directory
    (let ((dep (string-append directory "/dep"))
          (project (string-append directory "/project")))
      (make-input dep)
      (write-file (string-append project "/flake.scm")
                  (format #f "(flake (format 1)
 (inputs (dep (local ~s)))
 (outputs (lambda (in)
  `((packages (default . ,(input-output in 'dep 'packages 'default)))))))" dep))
      (lock-and-record! project)
      (git dep "symbolic-ref" "HEAD" "refs/heads/does-not-exist")
      (not (raises? (evaluate-flake-outputs %store project))))))

(focused-case "G12"
  (with-workspace directory
    (let ((dep (string-append directory "/dep"))
          (project (string-append directory "/project")))
      (make-input dep)
      (write-file (string-append project "/flake.scm")
                  (format #f "(flake (format 1)
 (inputs (dep (local ~s)))
 (outputs (lambda (in)
  `((packages (default . ,(input-output in 'dep 'packages 'default)))))))" dep))
      (lock-and-record! project)
      (git dep "symbolic-ref" "HEAD" "refs/heads/does-not-exist")
      (let ((output (evaluate-flake %store project 'packages 'default)))
        (build-derivations %store (list output))
        (string=? "grid" (contents
                          (string-append (derivation->output-path output)
                                         "/marker")))))))

(focused-case "G13"
  (with-workspace directory
    (let ((dep (string-append directory "/dep"))
          (project (string-append directory "/project")))
      (make-input dep)
      (write-file (string-append project "/flake.scm")
                  (format #f "(flake (format 1)
 (inputs (dep (local ~s)))
 (outputs (lambda (in)
  `((packages (default . ,(input-output in 'dep 'packages 'default)))))))" dep))
      (lock-and-record! project)
      (call-with-command-output
       (lambda ()
         (guix-shell "--bootstrap" project "--"
                     "/bin/sh" "-c"
                     "test \"$(cat \"$GUIX_ENVIRONMENT/marker\")\" = grid"))
       (lambda (output) #t)))))

(define %grid-tool-definition
  "(define (tool name text)
   (package (name name) (version \"0\") (source #f)
    (build-system trivial-build-system)
    (arguments (list #:guile %bootstrap-guile #:builder
      #~(call-with-output-file #$output
          (lambda (port) (display #$text port)))))
    (home-page #f) (synopsis #f) (description #f) (license #f)))")

(define (grafted-grid-flake unique)
  "A package with a replacement-bearing dependency, unique to this run."
  (format #f "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  ~a
  (define dependency
   (package (inherit (tool \"dependency\" \"original\"))
    (replacement (tool \"dependency\" \"replacement\"))))
  (define user
   (package (inherit (tool \"user\" \"~a\"))
    (inputs (list dependency))))
  `((packages (user . ,user)) (checks (user . ,user))))))"
          %grid-tool-definition unique))

(define (cores-grid-flake unique)
  (string-append
   "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  " %grid-tool-definition "
  (define dependency
   (package (inherit (tool \"dependency\" \"original\"))
    (replacement (tool \"dependency\" \"replacement\"))))
  (define user
   (package (inherit (tool \"user\" \"core-count-placeholder\"))
    (version \"" (number->string unique) "\")
    (arguments
     (list #:guile %bootstrap-guile #:builder
      #~(call-with-output-file #$output
          (lambda (port)
            (display (getenv \"NIX_BUILD_CORES\") port)
            (newline port)
            (display #$dependency port)))))
    (inputs (list dependency))))
  `((packages (user . ,user))))))"))

(focused-case "G3"
  (with-workspace directory
    (commit! directory `("flake.scm" . ,(cores-grid-flake (getpid))))
    (let ((grafted (evaluate-flake %store directory 'packages 'user
                                   #:build-options '((build-cores . 7)))))
      ;; The evaluator must build the ungrafted package to learn its
      ;; references. It is an input of the grafted derivation.
      (let ((ungrafted
              (find (lambda (input)
                      (let ((path (derivation-input-path input)))
                        (and (string-contains path "-user-")
                             (string-suffix? ".drv" path))))
                    (derivation-inputs grafted))))
        (and ungrafted
             (let ((plain (read-derivation-from-file
                           (derivation-input-path ungrafted))))
               (build-derivations %store (list plain))
               (string=? "7" (call-with-input-file
                                 (derivation->output-path plain)
                               read-line))))))))

(define (grid-local-package text name)
  (eval `(begin
           (use-modules (guix) (guix build-system trivial)
                        (gnu packages bootstrap))
           ,@(call-with-input-string
                 (string-append "(" %grid-tool-definition text " "
                                (symbol->string name) ")")
               read))
        (make-fresh-user-module)))

(focused-case "G4"
  (with-workspace directory
    (let* ((text (format #f "(define user
  (package (inherit (tool \"user\" \"~a\"))
   (inputs (list dependency))))
(define dependency
  (package (inherit (tool \"dependency\" \"original\"))
   (replacement (tool \"dependency\" \"replacement\"))))"
                         (getpid)))
           (ungrafted (derivation-file-name
                       (package-derivation %store
                                           (grid-local-package text 'user)
                                           #:graft? #f))))
      (commit! directory `("flake.scm" . ,(grafted-grid-flake (getpid))))
      (and (equal? `((packages user ,ungrafted) (checks user ,ungrafted))
                   (evaluate-flake-outputs %store directory))
           ;; Listing must not build the package to discover graft references.
           (not (valid-path? %store
                             (derivation->output-path
                              (read-derivation-from-file ungrafted))))))))

(focused-case "G11"
  (with-workspace directory
    (let ((dep (string-append directory "/dep"))
          (project (string-append directory "/project"))
          (text "(flake (format 1) (outputs (lambda (in) '())))"))
      (commit! dep `("flake.scm" . ,text))
      (write-file (string-append project "/flake.scm")
                  (format #f "(flake (format 1)
 (inputs (dep (local ~s))) (outputs (lambda (in) '())))" dep))
      (lock-flake project)
      (let ((new-commit (commit! dep '("newer" . "newer")))
            (lock-file (string-append project "/guix.lock"))
            (overrides (list (cons 'dep (parse-input-override 'dep dep)))))
        (define (resolved-commit)
          (lock-node-commit
           (input-node (effective-flake-lock project #:overrides overrides)
                       'dep)))
        (and (string=? new-commit (resolved-commit))
             ;; An override affects this run only, not the recorded lock.
             (not (string-contains (contents lock-file) new-commit)))))))

(focused-case "G9"
  (with-workspace directory
    (for-each (lambda (name)
                (write-file (string-append directory "/" name) name))
              '("a/selected" "a/sibling" "a/nested/other" "dir/one"
                "dir/sub/two" "dir-other/outside"))
    (let* ((context (make-context "x86_64-linux" #f '() directory #f '()))
           (file-set (source-set context "a/selected"))
           (directory-set (source-set context "dir"))
           (shared-set (source-set context "a/selected" "a/nested/other")))
      (define (has? tree name)
        (file-exists? (string-append tree "/" name)))
      (and (has? file-set "a/selected")
           (not (has? file-set "a/sibling"))
           (not (has? file-set "a/nested/other"))
           (has? directory-set "dir/one")
           (has? directory-set "dir/sub/two")
           (not (has? directory-set "dir-other/outside"))
           (has? shared-set "a/selected")
           (has? shared-set "a/nested/other")
           (not (has? shared-set "a/sibling"))))))

(define (colliding-flake-text)
  "A shell with two same-name packages, for the shell-lowering case."
  "(flake (format 1)
 (outputs (lambda (in)
  (use-modules (guix) (guix build-system trivial) (gnu packages bootstrap))
  (define (tool text)
   (package
    (name \"same\") (version \"0\") (source #f)
    (build-system trivial-build-system)
    (arguments (list #:guile %bootstrap-guile #:builder
      #~(call-with-output-file #$output
          (lambda (port) (display #$text port)))))
    (home-page #f) (synopsis #f) (description #f) (license #f)))
  `((shells (default . ,(shell (packages
     (list (tool \"one\") (tool \"two\"))))))))))")

(focused-case "G5"
  (with-workspace directory
    (commit! directory `("flake.scm" . ,(colliding-flake-text)))
    (match (evaluate-flake-outputs %store directory)
      ((('shells 'default listed))
       (string=? listed
                 (derivation-file-name
                  (evaluate-flake-shell %store directory 'default
                                        #:graft? #f)))))))

;;;
;;; The case list (generated by gen-grid.sh; kept in sync with
;;; work/flake-regressions/grid-cases.txt).  Each entry:
;;; (ID KIND REF MODE AS LAYOUT STATE CONTENT DEPTH PATH)
;;;

(define %cases
  '(
    (F001 git branch committed auto root normal plain direct na )
    (F002 git commit committed flake subdir stale untracked nested na )
    (F003 git none committed library root unborn ignored nested na )
    (F004 git tag committed source subdir no-commit exec-bit direct na )
    (F005 local commit committed library input-subdir missing-commit symlink direct inside )
    (F006 local none worktree auto linked-worktree dirty exec-bit nested ../outside )
    (F007 local none worktree flake detached normal space-name direct absolute )
    (F008 local commit committed source shallow not-git plain nested absolute )
    (F009 local none worktree source root dirty untracked direct inside )
    (F010 local commit committed auto subdir unborn ignored direct ../outside )
    (F011 git branch committed library subdir dirty space-name nested na )
    (F012 git tag committed flake root missing-commit symlink nested na )
    (F013 local commit committed auto detached no-commit space-name nested inside )
    (F014 local none committed flake linked-worktree stale plain direct inside )
    (F015 git branch committed flake root stale exec-bit direct na )
    (F016 git branch committed source subdir normal symlink nested na )
    (F017 git tag committed auto root stale space-name direct na )
    (F018 git tag committed library root normal untracked direct na )
    (F019 local commit committed library linked-worktree not-git exec-bit direct absolute )
    (F020 local commit committed library root no-commit plain direct ../outside )
    (F021 local none worktree auto input-subdir dirty symlink nested absolute )
    (F022 local none worktree flake shallow normal ignored direct inside )
    (F023 local none committed source subdir missing-commit space-name direct ../outside )
    (F024 git branch committed auto root missing-commit untracked direct na )
    (F025 git branch committed flake root no-commit ignored direct na )
    (F026 git branch committed flake subdir unborn plain direct na )
    (F027 local commit committed flake input-subdir dirty plain direct ../outside )
    (F028 local commit committed source input-subdir normal exec-bit direct inside )
    (F029 local none committed auto shallow no-commit untracked direct ../outside )
    (F030 local none committed auto detached not-git symlink direct ../outside )
    (F031 git tag committed source root dirty ignored direct na )
    (F032 git tag committed source root unborn plain direct na )
    (F033 local none worktree library detached dirty plain direct inside )
    (F034 local none worktree auto subdir normal untracked direct absolute )
    (F035 local none committed library shallow stale symlink direct ../outside )
    (F036 local none committed source detached stale ignored direct absolute )
    (F037 local none committed source linked-worktree unborn untracked direct inside )
    (F038 local none committed flake subdir not-git untracked direct inside )
    (F039 local none committed auto detached missing-commit exec-bit direct absolute )
    (F040 local none committed auto detached unborn untracked direct absolute )
    (F041 local none committed auto input-subdir no-commit untracked direct absolute )
    (F042 local none committed auto input-subdir not-git ignored direct inside )
    (F043 local none committed auto input-subdir stale space-name direct inside )
    (F044 local none committed auto input-subdir unborn exec-bit direct inside )
    (F045 local none committed auto linked-worktree missing-commit ignored direct inside )
    (F046 local none committed auto linked-worktree no-commit symlink direct inside )
    (F047 local none committed auto linked-worktree normal space-name direct ../outside )
    (F048 local none committed auto root not-git space-name direct absolute )
    (F049 local none committed auto shallow dirty exec-bit direct inside )
    (F050 local none committed auto shallow missing-commit plain direct inside )
    (F051 local none committed auto shallow unborn space-name direct inside )
    (F052 git none committed auto root unborn symlink direct na )
    (F053 local branch committed auto root normal plain direct inside )
    (F054 local tag committed auto root normal plain direct inside )
    (F055 local commit worktree auto root normal plain direct inside )
    (F056 local commit worktree flake detached normal exec-bit direct inside )
    (F057 local none committed auto root not-git plain direct inside )
    (F058 local none committed auto root no-commit plain direct inside )
    (F059 local none committed flake root missing-commit plain direct inside )
))

;;; Run one case: build the input and the consumer, lock, and observe.
;;; The observation here is 'guix flake show' (evaluation) and, for usable
;;; cases, 'guix shell' (the input handle as a shell) and 'guix build'.

(define (run-case id kind ref mode as layout state content depth path)
  (with-workspace directory
    (let ((input  (if (eq? path 'inside)
                      (string-append directory "/parent/input")
                      (string-append directory "/input")))
          (parent (string-append directory "/parent")))
      (make-input input)
      (apply-content! input content)
      (apply-layout! input layout)
      (let ((locked (git input "rev-parse" "HEAD"))
            ;; Where the consumer finds the input: for subdir the flake is
            ;; one level down.
            (input-path (if (memq layout '(subdir input-subdir))
                            (string-append input "/sub")
                            input)))
        (commit! parent `("flake.scm" . ,(consumer-text kind ref mode as
                                                        (if (eq? kind 'git)
                                                            ;; A git input
                                                            ;; names the
                                                            ;; repository
                                                            ;; root; a flake
                                                            ;; in a
                                                            ;; subdirectory
                                                            ;; is not a flake
                                                            ;; at the root.
                                                            input
                                                            (case path
                                                              ((inside)
                                                               (if (memq layout '(subdir input-subdir))
                                                                   "input/sub"
                                                                   "input"))
                                                              ((../outside)
                                                               (if (memq layout '(subdir input-subdir))
                                                                   "../input/sub"
                                                                   "../input"))
                                                              ((absolute) input-path)
                                                              (else input-path)))
                                                        locked)))
        (cond
         ;; Declaration-level refusals (invalid pairs).
         ((and (eq? kind 'local) (memq ref '(branch tag)))
          (test-assert (format #f "~a: local input with a branch or tag refused" id)
            (raises? (lock-flake parent))))
         ((and (eq? kind 'local) (eq? ref 'commit) (eq? mode 'worktree))
          (test-assert (format #f "~a: local worktree with a commit refused" id)
            (raises? (lock-flake parent))))
         ;; Repository-state refusals that surface on use.
         ((eq? state 'not-git)
          (apply-state! input state locked layout)
          (test-assert (format #f "~a: not a checkout refused" id)
            (raises? (lock-flake parent))))
         ((eq? state 'no-commit)
          (apply-state! input state locked layout)
          (test-assert (format #f "~a: no commit refused" id)
            (raises? (lock-flake parent))))
         ((eq? state 'missing-commit)
          ;; Lock a valid tree, then move the lock to a commit that is not
          ;; there: show and lock must name the lock (G8).  The commit the
          ;; lock records is the tag's or branch's, which need not be HEAD.
          (lock-flake parent)
          (let* ((file (string-append parent "/guix.lock"))
                 (text (contents file))
                 (recorded (and (string-match "commit \"([0-9a-f]{40})\"" text)
                                (match:substring
                                 (string-match "commit \"([0-9a-f]{40})\"" text)
                                 1))))
            (write-file file
                        (string-replace-substring
                         text recorded
                         "0000000000000000000000000000000000000000")))
          (test-assert (format #f "~a: a missing locked commit named" id)
            (raises? (evaluate-flake-outputs %store parent))))
         ;; A git input whose flake is in a subdirectory is not a flake at
         ;; the root: as=auto, as=flake and as=library refuse ("only a
         ;; source"); as=source uses the whole tree.
         ((and (eq? kind 'git) (memq layout '(subdir input-subdir))
               (memq as '(auto flake library)))
          (test-assert (format #f "~a: a flake in a subdirectory is not at the root" id)
            (raises? (lock-flake parent))))
         ;; Usable cases: lock, show, and the input handle as a shell.
         (else
          (if (eq? state 'unborn)
              (begin
                ;; Lock first, then make the input's HEAD unborn: the lock
                ;; names the commit to use even without a HEAD (G10/G12).
                (lock-flake parent)
                (apply-state! input state locked layout)
                (test-assert (format #f "~a: unborn HEAD tolerated" id)
                  (not (raises?
                        (evaluate-flake-outputs %store parent)))))
              (begin
                (apply-state! input state locked layout)
                (test-assert (format #f "~a: lock and show work" id)
                  (let ((lock (lock-flake parent)))
                    (and (flake-lock? lock)
                         (not (raises?
                               (evaluate-flake-outputs %store parent))))))))))))))

(for-each
 (lambda (case)
   (match case
     ((id kind ref mode as layout state content depth path)
      (when (and (selected-fixtures?)
                 (or (not %filter) (member (symbol->string id) %filter)))
        (run-case id kind ref mode as layout state content depth path)))))
 %cases)

(test-end "flake-grid")
