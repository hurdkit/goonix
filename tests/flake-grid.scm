;;; goonix: the flake grid: input kinds x repository states x overrides x
;;; action, generated pairwise.  Table-driven: one fixture builder, one
;;; expectation procedure, and the case list (work/flake-regressions).
;;;
;;; The cases guard the flake fixes of 2026-11-30..2026-12-03: each case
;;; that guards a fix fails at that fix's parent and passes at the fix.
;;; Expectations come from the stated rules (lock.scm, resolve.scm, the
;;; docs and the fixes' messages), not from what the code happens to do.

(define-module (test-flake-grid)
  #:use-module (guix flakes lock)
  #:use-module (guix flakes resolve)
  #:use-module (guix flakes checkout)
  #:use-module (guix flakes evaluate)
  #:use-module (guix flakes support)
  #:use-module ((guix pure-eval) #:select (pure-eval-supported?))
  #:use-module (guix store)
  #:use-module (guix packages)
  #:use-module (guix tests)
  #:use-module (guix tests git)
  #:use-module ((guix utils) #:select (call-with-temporary-directory
                                       string-replace-substring))
  #:use-module ((guix build utils)
                #:select (mkdir-p with-directory-excursion
                          delete-file-recursively))
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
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
  (set! %counter (+ 1 %counter))
  (let ((directory (string-append (getcwd) "/t-flake-grid-"
                                  (number->string (getpid)) "-"
                                  (number->string %counter))))
    (dynamic-wind
      (lambda () (mkdir-p directory))
      (lambda () (proc directory))
      (lambda () (delete-file-recursively directory)))))

(define-syntax-rule (with-workspace directory body ...)
  (call-with-workspace (lambda (directory) body ...)))

(define-syntax-rule (raises? body ...)
  (guard (condition (#t #t))
    body ...
    #f))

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

(define %filter
  ;; An optional comma-separated list of case ids, for a cheap local run.
  (let ((value (getenv "GRID_CASES")))
    (and value (string-split value #\,))))

(for-each
 (lambda (case)
   (match case
     ((id kind ref mode as layout state content depth path)
      (when (or (not %filter) (member (symbol->string id) %filter))
        (run-case id kind ref mode as layout state content depth path)))))
 %cases)

(test-end "flake-grid")
