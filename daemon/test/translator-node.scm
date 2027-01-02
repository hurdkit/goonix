;; The client of translator-node.sh: a derivation whose builder makes its
;; output a directory with a file and a passive translator on the directory,
;; and then fails; or a collection with such a directory in the store.  The
;; translator writes MARKER when it starts, and either ends or never answers.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (ice-9 textual-ports)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define failures 0)
(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define (say fmt . arguments)
  (apply format #t fmt arguments)
  (newline))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define marker (getenv "TRANSLATOR_NODE_MARKER"))
(define set-marker (getenv "TRANSLATOR_NODE_SET"))
(define path (getenv "TRANSLATOR_NODE_PATH"))
(define (there? path) (file-exists? path))

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

;; The names in DIR, by readdir alone: nothing of a node is looked at.
(define (names-in dir)
  (let ((port (opendir dir)))
    (let loop ((found '()))
      (let ((entry (readdir port)))
        (if (eof-object? entry)
            (begin (closedir port) found)
            (loop (cons entry found)))))))

;; ARM is the translator's answer: "exit" to end at once, "never" to sleep.
(define (translator arm)
  (add-text-to-store store (string-append "translator-" arm ".sh")
                     (string-append "#!/bin/sh\n"
                                    "echo started > " marker "\n"
                                    (if (string=? arm "never")
                                        (string-append "PATH=" path "\n"
                                                       "exec sleep 100000\n")
                                        "exit 0\n"))))

(define (builder script)
  (add-text-to-store store "build-translator.sh"
                     (string-append "set -e\nPATH=" path "\n"
                                    "mkdir \"$out\"\n"
                                    "echo x > \"$out/x\"\n"
                                    "settrans -p \"$out\" /bin/sh " script "\n"
                                    "echo set > " set-marker "\n"
                                    "exit 1\n")))

(define (derivation-of arm)
  (let* ((script (translator arm))
         (body (builder script)))
    (derivation store "translator-out" shell (list "-e" body)
                #:sources (list shell body script))))

(define (build arm)
  (let* ((drv (derivation-of arm))
         (out (derivation->output-path drv))
         (name (basename out)))
    (say "  out ~a" out)
    (guard (c ((store-protocol-error? c)
               (say "  build error: ~a" (store-protocol-error-message c))))
      (build-derivations store (list drv))
      (expect "the build fails" #f))
    (expect "the builder has set the translator" (there? set-marker))
    (expect "the build's ending does not start the translator"
            (not (there? marker)))
    (expect "nothing of the failed build is left in the store"
            (not (member name (names-in (dirname out)))))))

(define (collect)
  (let* ((left (getenv "TRANSLATOR_NODE_LEFT"))
         (name (basename left)))
    (expect "the node is in the store" (member name (names-in (dirname left))))
    (guard (c ((store-protocol-error? c)
               (say "  collection error: ~a" (store-protocol-error-message c))
               (expect "the collection succeeds" #f)))
      (collect-garbage store)
      (expect "the collection succeeds" #t))
    (expect "the collection does not start the translator"
            (not (there? marker)))
    (expect "the collection removed the node"
            (not (member name (names-in (dirname left)))))))

(let ((step (cadr (command-line)))
      (arm (caddr (command-line))))
  (cond ((string=? step "build") (build arm))
        ((string=? step "gc") (collect))
        (else (error "unknown step" step))))
(close-connection store)
(exit (if (zero? failures) 0 1))
