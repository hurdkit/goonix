;; The client side of build-outputs.sh.
;;
;; Usage: build-outputs.scm CASE INPUTS USERS MODE
;;   Run CASE against the daemon of GUIX_DAEMON_SOCKET; INPUTS is the
;;   directory of the archives the builders unpack, USERS "pool" when the
;;   daemon has build users, MODE "sandbox" or "direct".  Prints "CASE: pass".
(use-modules (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 textual-ports)
             (srfi srfi-1) (srfi srfi-34))

(define case-name (cadr (command-line)))
(define inputs (caddr (command-line)))
(define build-users? (string=? (cadddr (command-line)) "pool"))
(define sandbox? (string=? (list-ref (command-line) 4) "sandbox"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define (bootstrap name)
  (add-to-store store name #t "sha256"
                (search-bootstrap-binary name "x86_64-linux")))
(define shell (bootstrap "bash"))
(define mkdir (bootstrap "mkdir"))
(define tar (bootstrap "tar"))

(define* (make script #:key (outputs '("out")) input)
  (let ((builder (add-text-to-store
                  store (string-append "outputs-" case-name ".sh") script))
        (input (and input
                    (add-to-store store input #f "sha256"
                                  (string-append inputs "/" input)))))
    (derivation store (string-append "outputs-" case-name)
                shell (list "-e" builder)
                #:outputs outputs
                #:sources (cons* shell mkdir tar builder
                                 (if input (list input) '()))
                #:env-vars `(("mkdir" . ,mkdir) ("tar" . ,tar)
                             ,@(if input `(("input" . ,input)) '())))))

(define* (output drv #:optional (name "out"))
  (derivation->output-path drv name))

;; #t, or why the build of DRV failed.
(define* (build drv #:optional (connection store) (mode (build-mode normal)))
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-derivations connection (list drv) mode)
    #t))

(define (contents file)
  (call-with-input-file file get-string-all))

(define failures '())
(define (expect what ok)
  (unless ok
    (set! failures (cons what failures))
    (format #t "  not so: ~a~%" what)))

;; A shell command that makes, below the current directory, names too long to
;; be used whole.
(define deep "n=$(printf 'a%.0s' {1..200}); i=0
while [ $i -lt 30 ]; do \"$mkdir\" $n; cd -P $n; i=$((i+1)); done
echo deep > file\n")

(cond
 ;; A builder leaves in its build directory, and in its /tmp where that is its
 ;; own, a tree that is not easy to delete: the build succeeds, the tree goes,
 ;; and what a link in it pointed at stays.
 ((string=? case-name "deep")
  (let* ((drv (make (string-append
                     "\"$mkdir\" \"$out\"; cd \"$NIX_BUILD_TOP\"
\"$tar\" xpf \"$input\"\n"
                     (if sandbox? (string-append "( cd /tmp\n" deep ")\n") "")
                     deep)
                    #:input "tree.tar")))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "the output is valid" (valid-path? store (output drv)))
    (expect "what a link pointed at is there"
            (equal? (contents (string-append inputs "/sentinel/file"))
                    "keep"))))
 (else (error "no such case" case-name)))

(if (null? failures)
    (format #t "~a: pass~%" case-name)
    (begin (format #t "~a: FAIL~%" case-name) (exit 1)))
