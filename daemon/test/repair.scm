;; The client side of repair.sh: repairs of damaged and missing store items,
;; and what tells that they are damaged, in a daemon that repair.sh started.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             ((gcrypt hash) #:prefix gcrypt:)
             ((guix serialization) #:select (write-file))
             (gnu packages bootstrap)
             ((guix build syscalls) #:select (lock-file unlock-file))
             (ice-9 textual-ports)
             (ice-9 format)
             (rnrs bytevectors)
             (srfi srfi-1)
             (srfi srfi-11)
             (srfi srfi-34))

(define signal (getenv "REPAIR_SIGNAL"))
(define sandboxed? (equal? (getenv "REPAIR_SANDBOXED") "1"))
;; C++ replaces a result that differs without a word.
(define warns? (not (equal? (getenv "REPAIR_QUIET") "1")))
(%graft? #f)

(define failures 0)

(define (connect substitutes?)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:offload? #f #:use-substitutes? substitutes?
                       #:substitute-urls (%test-substitute-urls))
    store))

(define (shell store)
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define (file name suffix)
  (string-append signal "/" name suffix))

(define (put name suffix text)
  (call-with-output-file (file name suffix)
    (lambda (port) (display text port))))

(define (runs name)
  (if (file-exists? (file name ".runs"))
      (length (filter (negate string-null?)
                      (string-split (contents (file name ".runs")) #\newline)))
      0))

(define (contents path)
  (call-with-input-file path get-string-all))

;; Each builder notes that it ran, fails when NAME.fail is there, and writes
;; the value of NAME.value.
(define (prelude name)
  (string-append "s=" signal "/" name "\n"
                 "echo run >> $s.runs\n"
                 "if test -e $s.fail; then exit 1; fi\n"
                 "read -r value < $s.value\n"))

(define* (make store name
               #:key (body "echo \"$value\" > $out\n") (outputs '("out"))
               (inputs '()) hash (addressing 'input))
  (put name ".value" "one\n")
  (let ((bash (shell store)))
    (derivation store name bash (list "-c" (string-append (prelude name) body))
                #:inputs (map derivation-input inputs)
                #:sources (list bash)
                #:outputs outputs
                #:env-vars (map (lambda (drv)
                                  (cons "dependency"
                                        (derivation->output-path drv)))
                                inputs)
                #:hash hash #:hash-algo (and hash 'sha256)
                #:addressing addressing)))

(define (realise store drv . mode)
  (apply build-derivations store (list drv) mode))

;; Return #f when DRV is repaired, else the daemon's message.
(define (repair store drv)
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (realise store drv (build-mode repair))
    #f))

(define (repair/log store drv)
  (let* ((port (open-output-string))
         (failure (parameterize ((current-build-output-port port))
                    (repair store drv))))
    (values failure (get-output-string port))))

(define (verify-repair store)
  (verify-store store #:check-contents? #t #:repair? #t))

(define (sound? store)
  (verify-store store #:check-contents? #t))

;; Overwrite PATH, a regular file, keeping its size: C++ and ours compare the
;; size of a deduplicated file first.
(define (damage path)
  (let ((text (make-string (stat:size (stat path)) #\x)))
    (chmod path #o644)
    (call-with-output-file path (lambda (port) (display text port)))
    (chmod path #o444)))

(define (damaged? path)
  (let ((text (contents path)))
    (and (not (string-null? text))
         (string-every #\x text))))

(define (unlink-item path)
  (chmod (dirname path) #o755)
  (delete-file path))

(define-syntax-rule (expect what condition)
  (unless condition
    (throw 'expectation what)))

(define (test-case name thunk)
  (catch #t
    (lambda ()
      (thunk)
      (format #t "PASS ~a~%" name))
    (lambda (key . arguments)
      (set! failures (+ 1 failures))
      (format #t "FAIL ~a: ~s ~s~%" name key arguments)))
  (force-output))

(define (tag name)
  (string-append name (if sandboxed? "-sandboxed" "-direct")))

(define-syntax-rule (define-repair-case (store name) label body ...)
  (test-case label
    (lambda ()
      (let ((store (connect #f))
            (name (tag label)))
        body ...
        (close-connection store)))))

(define-repair-case (store name) "failing-repair-leaves-path"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".fail" "")
    (expect "the repair fails" (repair store drv))
    (expect "the path is there" (file-exists? out))
    (expect "it is as it was" (damaged? out))
    (expect "it is still valid" (valid-path? store out))
    (delete-file (file name ".fail"))
    (expect "the repair succeeds" (not (repair store drv)))
    (expect "restored" (equal? "one\n" (contents out)))))

(define-repair-case (store name) "damaged-output-restored"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (call-with-values (lambda () (repair/log store drv))
      (lambda (failure log)
        (expect "the repair succeeds" (not failure))
        (expect "no warning" (not (string-contains log "not what was registered")))))
    (expect "restored" (equal? "one\n" (contents out)))
    (expect "built twice" (= 2 (runs name)))
    (expect "database and store agree" (sound? store))))

(define-repair-case (store name) "differing-result-registered"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".value" "two\n")
    (call-with-values (lambda () (repair/log store drv))
      (lambda (failure log)
        (expect "the repair succeeds" (not failure))
        (when warns?
          (expect "one warning"
                  (= 1 (count (lambda (line)
                                (string-contains line "not what was registered"))
                              (string-split log #\newline)))))))
    (expect "the new result" (equal? "two\n" (contents out)))
    (expect "database and store agree" (sound? store))))

(define-repair-case (store name) "only-damaged-output-replaced"
  (let* ((drv (make store name #:outputs '("out" "doc")
                    #:body "echo \"$value out\" > $out\necho \"$value doc\" > $doc\n"))
         (out (derivation->output-path drv "out"))
         (doc (derivation->output-path drv "doc")))
    (realise store drv)
    (let ((inode (stat:ino (stat out))))
      (damage doc)
      (expect "the repair succeeds" (not (repair store drv)))
      (expect "restored" (equal? "one doc\n" (contents doc)))
      (expect "the sound output is the same file" (= inode (stat:ino (stat out))))
      (expect "database and store agree" (sound? store)))))

(define-repair-case (store name) "missing-output-rebuilt"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (unlink-item out)
    (expect "the repair succeeds" (not (repair store drv)))
    (expect "restored" (equal? "one\n" (contents out)))
    (expect "database and store agree" (sound? store))))

(define-repair-case (store name) "intact-outputs-not-built"
  (let ((drv (make store name)))
    (realise store drv)
    (expect "the repair succeeds" (not (repair store drv)))
    (expect "built once" (= 1 (runs name)))))

(define-repair-case (store name) "large-output-restored"
  (let* ((drv (make store name
                    #:body (string-append
                            "x=0123456789abcdef\n"
                            "for i in 1 2 3 4 5 6 7 8 9 10; do x=$x$x; done\n"
                            "echo \"$value $x\" > $out\n")))
         (out (derivation->output-path drv)))
    (realise store drv)
    (let ((good (contents out)))
      (damage out)
      (expect "the repair succeeds" (not (repair store drv)))
      (expect "restored, not from the damaged link" (equal? good (contents out)))
      (expect "database and store agree" (sound? store)))))

(define-repair-case (store name) "fixed-output-wrong-result-refused"
  (let* ((drv (make store name
                    #:hash (gcrypt:sha256 (string->utf8 "one\n"))))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".value" "two\n")
    (expect "the repair fails" (repair store drv))
    (expect "it is as it was" (damaged? out))
    (put name ".value" "one\n")
    (expect "the repair succeeds" (not (repair store drv)))
    (expect "restored" (equal? "one\n" (contents out)))
    (expect "database and store agree" (sound? store))))

(define-repair-case (store name) "content-addressed-restored"
  (let ((drv (make store name #:addressing 'content)))
    (realise store drv)
    (let ((out (realised-output-path store drv "out")))
      (damage out)
      (put name ".value" "two\n")
      (expect "another content is refused" (repair store drv))
      (expect "it is as it was" (damaged? out))
      (put name ".value" "one\n")
      (expect "the repair succeeds" (not (repair store drv)))
      (expect "restored" (equal? "one\n" (contents out)))
      (expect "database and store agree" (sound? store)))))

(define-repair-case (store name) "verify-repairs"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".fail" "")
    (expect "verify reports what it cannot repair" (not (verify-repair store)))
    (expect "it is as it was" (damaged? out))
    (delete-file (file name ".fail"))
    (expect "verify repairs" (verify-repair store))
    (expect "restored" (equal? "one\n" (contents out)))
    (expect "database and store agree" (sound? store))))

;; What a daemon that ends between the two names of a replacement leaves.
(define-repair-case (store name) "verify-repairs-missing-referred"
  (let* ((input (make store (string-append name "-input")))
         (drv (make store name #:inputs (list input)
                    #:body "echo \"$dependency\" > $out\n"))
         (below (derivation->output-path input)))
    (realise store drv)
    (unlink-item below)
    (expect "verify repairs" (verify-repair store))
    (expect "restored" (equal? "one\n" (contents below)))
    (expect "database and store agree" (sound? store))))

;; C <- B <- A, where B's output does not refer to C's.
(define-repair-case (store name) "intact-input-not-realised-again"
  (let* ((c-name (string-append name "-c"))
         (c (make store c-name))
         (b (make store (string-append name "-b") #:inputs (list c)))
         (a (make store name #:inputs (list b)))
         (c-out (derivation->output-path c)))
    (realise store a)
    ;; Its temporary roots keep the outputs as long as it lasts.
    (close-connection store)
    (sleep 1)
    (set! store (connect #f))
    (delete-paths store (list c-out))
    (expect "the deepest output is gone" (not (valid-path? store c-out)))
    (damage (derivation->output-path a))
    (expect "the repair succeeds" (not (repair store a)))
    (expect "it is still gone" (not (valid-path? store c-out)))
    (expect "it was built once" (= 1 (runs c-name)))))

(define-repair-case (store name) "substitute-repairs"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".fail" "")
    (with-derivation-substitute drv "one\n"
      (let ((substituting (connect #t)))
        (expect "the repair succeeds" (not (repair substituting drv)))
        (expect "restored" (equal? "one\n" (contents out)))
        (expect "not built" (= 1 (runs name)))
        (expect "database and store agree" (sound? substituting))
        (damage out)
        (expect "verify repairs" (verify-repair substituting))
        (expect "restored by verify" (equal? "one\n" (contents out)))
        (close-connection substituting)))))

(define-repair-case (store name) "substitute-with-wrong-hash-not-used"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".fail" "")
    (with-derivation-substitute drv "other"
      (sha256 => (make-bytevector 32 0))
      (let ((substituting (connect #t)))
        (expect "the repair fails" (repair substituting drv))
        (expect "it is as it was" (damaged? out))
        (close-connection substituting)))
    (delete-file (file name ".fail"))
    (expect "the repair succeeds" (not (repair store drv)))))

(define-repair-case (store name) "substitute-repair-waits-for-path-lock"
  (let* ((drv (make store name))
         (out (derivation->output-path drv)))
    (realise store drv)
    (damage out)
    (put name ".fail" "")
    (with-derivation-substitute drv "one\n"
      (let* ((lock (lock-file (string-append out ".lock")))
             (child (primitive-fork)))
        (when (zero? child)
          (primitive-_exit
           (catch #t
             (lambda () (if (repair (connect #t) drv) 1 0))
             (lambda _ 2))))
        (sleep 5)
        (expect "the repair waits" (equal? 0 (car (waitpid child WNOHANG))))
        (expect "the path is untouched" (damaged? out))
        (unlock-file lock)
        (expect "the repair then succeeds"
                (equal? 0 (status:exit-val (cdr (waitpid child)))))
        (expect "restored" (equal? "one\n" (contents out)))))))

(define (nar-hash item)
  (let-values (((port get) (gcrypt:open-sha256-port)))
    (write-file item port)
    (close-port port)
    (get)))

;; The last case: it leaves damaged items behind, which nothing can rebuild.
;; What is stored after a file was damaged must not be registered with the
;; damaged contents' hash, or nothing could tell that it is damaged.
(define-repair-case (store name) "damaged-link-does-not-hide"
  (let ((text (string-append name (make-string 10000 #\a)))
        (reference (file name ".reference")))
    (call-with-output-file reference (lambda (port) (display text port)))
    (let ((first (add-text-to-store store (string-append name "-first") text))
          (expected (nar-hash reference))
          (drv (make store name #:body "printf '%s' \"$value\" > $out\n")))
      (define (registered-as-given? item)
        (bytevector=? expected (path-info-hash (query-path-info store item))))
      (damage first)
      (expect "text: its own hash is registered"
              (registered-as-given?
               (add-text-to-store store (string-append name "-text") text)))
      (expect "added file: its own hash is registered"
              (registered-as-given?
               (add-to-store store (string-append name "-file") #f "sha256"
                             reference)))
      (put name ".value" text)
      (realise store drv)
      (expect "build output: its own hash is registered"
              (registered-as-given? (derivation->output-path drv))))))

(exit (if (zero? failures) 0 1))
