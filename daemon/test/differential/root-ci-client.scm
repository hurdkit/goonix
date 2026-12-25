;; PR #6 CI-like regression client.
;; Run inside the user namespace as a client WITHOUT GUIX_LOG_DIRECTORY.
;; Builds: builtin:download (file:// URI), builtin:git-download (local repo),
;; one ordinary derivation in the chroot, a deliberately failing derivation
;; whose log `guix build --log-file` must find in /var/log/guix, and a
;; derivation whose transitive fixed-output source has been deleted (the store
;; keeps packages but not their sources, as CI restores it).
;;
;; Args: WORK-DIR GIT-REV PAYLOAD-HASH GIT-HASH
(use-modules (guix store) (guix derivations) (guix monads) (guix download)
             (guix git-download) (guix hash) (guix base32) (guix tests)
             (guix utils) (gnu packages bootstrap)
             (gcrypt hash) (rnrs io ports) (rnrs bytevectors)
             (ice-9 match) (ice-9 textual-ports) (ice-9 string-fun) (ice-9 ftw) (srfi srfi-1) (srfi srfi-34))

(define work (cadr (command-line)))
(define gitrev (caddr (command-line)))
(define payload-hash-b32 (cadddr (command-line)))
(define git-hash-b32 (list-ref (command-line) 4))

(define store (open-connection))
(set-build-options store #:use-substitutes? #f)
(%graft? #f)

(define results '())
(define (record name ok)
  (set! results (cons (cons name ok) results))
  (format #t "~a: ~a~%" name (if ok "PASS" "FAIL"))
  ;; A timeout must not discard every completed result in stdio's buffer.
  (force-output))

(define url-fetch* (store-lower url-fetch))

;; --- 1. builtin:download (file:// URI -> builtin:download fixed-output drv) ---
(record "builtin:download"
  (guard (c (else (format #t "  download error: ~a~%" c) #f))
    (let* ((url "http://127.0.0.1:18080/payload.txt")
           (hash (nix-base32-string->bytevector payload-hash-b32))
           (drv (url-fetch* store url 'sha256 hash #:guile %bootstrap-guile))
           (out (derivation->output-path drv)))
      (and (build-derivations store (list drv))
           (file-exists? out)
           (valid-path? store out)))))

;; --- 2. builtin:git-download (local git repo) ---
(record "builtin:git-download"
  (guard (c (else (format #t "  git-download error: ~a~%" c) #f))
    (let* ((repo "git://127.0.0.1:19418/")
           (hash (nix-base32-string->bytevector git-hash-b32))
           (drv (run-with-store store
                  (git-fetch (git-reference (url repo) (commit gitrev))
                             'sha256 hash "git-checkout"))))
      (and (build-derivations store (list drv))
           (file-exists? (derivation->output-path drv))
           (valid-path? store (derivation->output-path drv))))))

;; --- 3. ordinary derivation in the chroot (bootstrap bash) ---
(define bash (add-to-store store "bash" #t "sha256"
                           (search-bootstrap-binary "bash" (%current-system))))
(record "ordinary-chroot-build"
  (guard (c (else (format #t "  ordinary build error: ~a~%" c) #f))
    (let* ((drv (derivation store "pr6-ordinary" bash
                            '("-c" "echo built > $out")
                            #:sources (list bash)))
           (out (derivation->output-path drv)))
      (and (build-derivations store (list drv))
           (file-exists? out)
           (valid-path? store out)))))

;; --- 4. failing derivation; its log must be findable via --log-file ---
(define fail-drv (derivation store "pr6-fail" bash
                             '("-c" "echo failing >&2; exit 1")
                             #:sources (list bash)))
(define fail-log
  (guard (c ((store-protocol-error? c)
             (derivation-log-file (derivation-file-name fail-drv))))
    (build-derivations store (list fail-drv))
    #f))
(record "failing-build-log-found"
  (and (string? fail-log) (file-exists? fail-log)))
(format #t "  fail-log: ~a~%" fail-log)

;; --- 5. a transitive fixed-output SOURCE need not be valid (PR #6 CI blocker) ---
;; A depends on B; B depends on a fixed-output source C.  Build B, delete C's
;; output (the store keeps packages but not their sources, as CI restores it),
;; then build A.  A must succeed: the chroot needs only the runtime closure of
;; A's direct inputs (B), never B's own build-time inputs (C).  C++ inputsRealised
;; never recurses into an input derivation's inputs.
(record "transitive-source-missing"
  (guard (c (else (format #t "  transitive-source error: ~a~%" c) #f))
    (let* ((c-content (string->utf8 "pr6 ci source payload\n"))
           (c-script (add-text-to-store store "pr6-c-builder.sh"
                       "printf \"pr6 ci source payload\\n\" > $out\n" (list)))
           (c (derivation store "pr6-ci-source" bash (list "-e" c-script)
                          #:inputs (list (list bash) (list c-script))
                          #:hash-algo 'sha256 #:hash (sha256 c-content)))
           (c-out (derivation->output-path c))
           (b-script (add-text-to-store store "pr6-b-builder.sh"
                       "printf \"hello-B\\n\" > $out\n" (list)))
           (b (derivation store "pr6-ci-b" bash (list "-e" b-script)
                          #:inputs (list (derivation-input c) (list bash) (list b-script))))
           (b-out (derivation->output-path b))
           (a-script (add-text-to-store store "pr6-a-builder.sh"
                       (string-append "read -r line < " b-out "\n"
                                      "printf \"%s-A\\n\" \"$line\" > $out\n") (list)))
           (a (derivation store "pr6-ci-a" bash (list "-e" a-script)
                          #:inputs (list (derivation-input b) (list bash) (list a-script))))
           (a-out (derivation->output-path a)))
      (build-derivations store (list b))
      (delete-paths store (list c-out))
      (and (not (valid-path? store c-out))
           (valid-path? store b-out)
           (build-derivations store (list a))
           (valid-path? store a-out)))))

;; --- 6. the chroot holds the runtime closure of the DIRECT inputs only ---
;; With every path present, A's builder lists the chroot store: B's output (a
;; direct input A references) must be there; C's output (B's own build-time
;; input, not in A's runtime closure) must NOT be there.  The recursive
;; derivationInputs leaks C (and every transitive build-time source) into the
;; chroot; C++ inputsRealised computeFSClosures only direct selected outputs.
(record "chroot-closure-no-transitive-source"
  (guard (c (else (format #t "  chroot-closure error: ~a~%" c) #f))
    (let* ((c-content (string->utf8 "pr6 closure source payload\n"))
           (c-script (add-text-to-store store "pr6-c2-builder.sh"
                       "printf \"pr6 closure source payload\\n\" > $out\n" (list)))
           (c (derivation store "pr6-ci2-source" bash (list "-e" c-script)
                          #:inputs (list (list bash) (list c-script))
                          #:hash-algo 'sha256 #:hash (sha256 c-content)))
           (c-out (derivation->output-path c))
           (b-script (add-text-to-store store "pr6-b2-builder.sh"
                       "printf \"hello-B\\n\" > $out\n" (list)))
           (b (derivation store "pr6-ci2-b" bash (list "-e" b-script)
                          #:inputs (list (derivation-input c) (list bash) (list b-script))))
           (b-out (derivation->output-path b))
           (a-script (add-text-to-store store "pr6-a2-builder.sh"
                       (string-append "read -r line < " b-out "\n"
                                      "for p in \"$NIX_STORE\"/*; do\n"
                                      "  printf \"%s\\n\" \"${p##*/}\"\n"
                                      "done > $out\n") (list)))
           (a (derivation store "pr6-ci2-a" bash (list "-e" a-script)
                          #:inputs (list (derivation-input b) (list bash) (list a-script))))
           (a-out (derivation->output-path a)))
      (build-derivations store (list b))
      (build-derivations store (list a))
      (let* ((listing (call-with-input-file a-out get-string-all))
             (c-base (basename c-out))
             (b-base (basename b-out)))
        (format #t "  chroot has B=~s C=~s~%"
                (string-contains listing b-base) (string-contains listing c-base))
        (and (string-contains listing b-base)
             (not (string-contains listing c-base)))))))

;; --- 7. indirect root under the configure-time state directory ---
;; The installed (CI-like) daemon gets only TMPDIR/LC_ALL/PATH, so
;; GUIX_STATE_DIRECTORY is unset.  C++ falls back to the configure-time
;; localstatedir/guix (globals.cc:64); the daemon must resolve the state
;; directory the same way, not fail with "no state directory".  Register a
;; built item as an indirect root: the link must appear under
;; <state>/gcroots/auto, find-roots must list it, and delete-paths must refuse
;; the rooted path as alive.
(define root-drv (derivation store "pr6-root" bash
                             '("-c" "echo rooted > $out")
                             #:sources (list bash)))
(define root-out (derivation->output-path root-drv))
(record "indirect-root-added"
  (guard (c (else (format #t "  indirect-root error: ~a~%" c) #f))
    (and (build-derivations store (list root-drv))
         (add-indirect-root store root-out)
         ;; The auto root link exists under the state directory's gcroots/auto.
         (let ((auto (string-append work "/var-guix/gcroots/auto")))
           (and (file-exists? auto)
                (let ((entries (scandir auto (lambda (e) (not (member e '("." "..")))))))
                  (and (pair? entries)
                       (any (lambda (e)
                              (let ((link (string-append auto "/" e)))
                                (and (eq? (stat:type (lstat link)) 'symlink)
                                     (string=? (readlink link) root-out))))
                            entries))))))))
(record "indirect-root-listed"
  (guard (c (else (format #t "  find-roots error: ~a~%" c) #f))
    (any (lambda (pair) (string=? (cdr pair) root-out)) (find-roots store))))
(record "indirect-root-alive"
  (guard (c ((store-protocol-error? c)
             (string-contains (store-protocol-error-message c) "alive"))
            (else (format #t "  delete-paths error: ~a~%" c) #f))
    (delete-paths store (list root-out))
    #f))

;; A bare build item is sent by operation 9 (build-things), without the
;; single-path validation of operation 10.  Refuse the malformed name itself,
;; rather than handing it to the substituter and reporting the helper's EOF.
;; store-path? is deliberately only a prefix check: this is a string that
;; 'guix build /gnu/store/garbled' keeps in its items and sends to operation 9.
(define bad-path (string-append (%store-prefix) "/garbled"))
;; Exercise the actual failure: with substitutes off, the daemon would reject
;; the missing item before it could hand the malformed name to a substituter.
(set-build-options store #:use-substitutes? #t)
(record "invalid-build-path-refused"
  (guard (c ((store-protocol-error? c)
             (format #t "  invalid path error: ~a~%"
                     (store-protocol-error-message c))
             (string-contains (store-protocol-error-message c) bad-path))
            (else (format #t "  invalid path error: ~a~%" c) #f))
    (build-derivations store (list bad-path))
    #f))

(set-build-options store #:use-substitutes? #f)
(record "connection-after-invalid-build-path"
  (guard (c (else (format #t "  connection error: ~a~%" c) #f))
    (let ((item (add-text-to-store store "valid-after-invalid-path"
                                   "connection still usable\n" '())))
      (valid-path? store item))))

;; A large but ordinary closure must build.  Each source has a distinct,
;; fixed-width name.  Its bind mount has two length-prefixed copies of its
;; path and a four-byte read-only flag in a GSP0002 plan, so these mounts
;; alone prove that the plan exceeds the old limit, before counting the
;; builder, its closure, arguments, environment, or the other plan fields.
;; The builder looks for every source in the sandbox, by a list of their names
;; which refers to none of them.
(record "large-sandbox-plan-build"
  (guard (c (else
             (when (store-protocol-error? c)
               ;; root-ci.sh retains both streams of this client in its log.
               (format #t "  large-sandbox-plan protocol error: ~a~%"
                       (store-protocol-error-message c)))
             (format #t "  large-sandbox-plan error: ~a~%" c)
             #f))
    (let* ((start (get-internal-real-time))
           (old-plan-limit (* 1024 1024))
           (source-name (lambda (n)
                          (format #f "root-ci-large-plan-source-~5,'0d" n)))
           (first (add-text-to-store store (source-name 0) "0\n"))
           (wire-bytes (+ 12 (* 2 (bytevector-length
                                   (string->utf8 first)))))
           (count (+ 1 (quotient (* 6 old-plan-limit) (* 5 wire-bytes))))
           (sources (cons first
                          (map (lambda (n)
                                 (add-text-to-store store (source-name n)
                                   (string-append (number->string n) "\n")))
                               (iota (- count 1) 1))))
           (listing (add-text-to-store store "root-ci-large-plan-list"
                                       (string-join sources "\n" 'suffix)))
           (script (string-append
                    "n=0; while read -r p; do test -f \"$p\" || "
                    "{ echo \"missing from the sandbox: $p\" >&2; exit 1; }; "
                    "n=$((n+1)); done < " listing "; "
                    "test $n = " (number->string count)
                    " && printf large-plan-built > $out"))
           ;; The builder is in the sandbox only as a declared input.
           (drv (derivation store "pr6-large-sandbox-plan" bash
                            (list "-c" script)
                            #:sources (cons* bash listing sources)))
           (out (derivation->output-path drv)))
      (format #t "  large-sandbox-plan: sources=~a source-mount-wire-bytes=~a ~
lower-bound=~a old-limit=~a~%"
              count wire-bytes (* count wire-bytes) old-plan-limit)
      (build-derivations store (list drv))
      (let ((elapsed (- (get-internal-real-time) start)))
        (format #t "  large-sandbox-plan: elapsed=~,3fs~%"
                (/ elapsed internal-time-units-per-second)))
      (and (file-exists? out)
           (valid-path? store out)
           (equal? "large-plan-built"
                   (call-with-input-file out get-string-all))))))

(close-connection store)
(let ((failed (filter (lambda (p) (not (cdr p))) results)))
  (format #t "SUMMARY: ~a/~a passed~%" (- (length results) (length failed)) (length results))
  (exit (if (null? failed) 0 1)))