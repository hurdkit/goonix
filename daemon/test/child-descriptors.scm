;; The client side of child-descriptors.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (rnrs bytevectors)
             (ice-9 textual-ports)
             (srfi srfi-34))

(define step (cadr (command-line)))
(define signal (getenv "DESCRIPTORS_SIGNAL"))
(define records (getenv "DESCRIPTORS_RECORDS"))
(%graft? #f)

(define* (connect #:key (offload? #t))
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:use-substitutes? (string=? step "list")
                       #:offload? offload? #:max-build-jobs 64
                       #:substitute-urls '("http://nothing.invalid"))
    store))

(define (build store name body)
  (let* ((shell (add-to-store store "bash" #t "sha256"
                              (search-bootstrap-binary "bash" (%current-system))))
         (script (add-text-to-store store (string-append name ".sh") body))
         (drv (derivation store name shell (list "-e" script)
                          #:sources (list shell script))))
    (build-derivations store (list drv))
    (derivation->output-path drv)))

(define (touch file)
  (call-with-output-file file (const #t)))

;; The helper that stands in for the programs of guix answers nothing of use.
(define (attempt thunk)
  (guard (c ((store-error? c) #f))
    (thunk)))

;; The descriptors of the shell, without the one for its script.  With builtins
;; only, and nothing redirected while they are looked at.
(define list-descriptors
  "list=
for f in /proc/$$/fd/*; do
  if test -L \"$f\" && ! test \"$f\" -ef \"$0\"; then list=\"$list ${f##*/}\"; fi
done
echo $list > $out\n")

(cond
 ;; A builder which runs until it is released, so that the daemon holds what
 ;; it holds for a build while other programs are started.
 ((string=? step "hold")
  (build (connect #:offload? #f) "held"
         (string-append ": > " signal "/held\n"
                        "while ! test -e " signal "/release; do\n"
                        "  read -t 1 _ <> " signal "/tick || true\n"
                        "done\n"
                        "echo done > $out\n")))
 ;; Have the daemon start each of its programs.
 ((string=? step "list")
  (let ((store (connect)))
    (attempt (lambda ()
               (substitutable-paths
                store (list (string-append (%store-prefix) "/"
                                           (make-string 32 #\a) "-absent")))))
    (let ((output (build store "listed" list-descriptors)))
      (call-with-output-file (string-append records "/builder.1")
        (lambda (port)
          (put-string port (call-with-input-file output get-string-all))))
      (attempt (lambda ()
                 (call-with-output-file (string-append records "/exported")
                   (lambda (port)
                     (export-paths store (list output) port #:sign? #t))))))
    (attempt (lambda ()
               (build-derivations
                store
                (list (derivation store "fetched" "builtin:download" '()
                                  #:env-vars '(("url" . "\"file:///none\""))
                                  #:hash-algo 'sha256
                                  #:hash (make-bytevector 32 0))))))
    (attempt (lambda () (collect-garbage (connect) 1)))))
 ;; Pairs of clients at once: one whose request goes on until it is released,
 ;; with the hook that was started for it, and one with a build which has to
 ;; end meanwhile.
 ((string=? step "many")
  (let ((count (string->number (caddr (command-line))))
        (wave (cadddr (command-line))))
    (let loop ((i 0) (children '()))
      (if (< i (* 2 count))
          (let ((child (primitive-fork)))
            (when (zero? child)
              (let ((name (string-append "many-" wave "-" (number->string i))))
                (catch #t
                  (lambda ()
                    (let ((store (connect)))
                      (if (even? i)
                          (begin
                            (build store name "echo done > $out\n")
                            (touch (string-append signal "/built-" name)))
                          (build store name
                                 (string-append
                                  "while ! test -e " signal "/release-" wave "; do\n"
                                  "  read -t 1 _ <> " signal "/tick || true\n"
                                  "done\n"
                                  "echo done > $out\n")))
                      (close-connection store)))
                  (lambda args
                    (format (current-error-port) "~a: ~s~%" name args)
                    (primitive-_exit 1))))
              (primitive-_exit 0))
            (loop (+ i 1) (cons child children)))
          (for-each waitpid children))))))
