;; Regression: a reference specifier is a store path by its syntax, valid or
;; not, or else the name of an output; anything else fails the build with
;; C++'s message (see reference-specifier.sh).  Each derivation below has one
;; of allowedReferences, allowedRequisites, disallowedReferences and
;; disallowedRequisites; its output refers to itself and to a text that refers
;; to the shell.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (srfi srfi-1) (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

;; Each case is run and reported; the file fails if any of them failed.
(define failures '())
(define (check name thunk)
  (let ((ok (catch #t thunk
              (lambda (key . args)
                (format #t "  ~a: ~s ~s~%" name key args)
                #f))))
    (format #t "~a: ~a~%" name (if ok "pass" "FAIL"))
    (unless ok (set! failures (cons name failures)))))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define shell (add-to-store store "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system))))

;; A store path by its syntax that is not valid: the output of a derivation
;; that is never built, as %bootstrap-binutils is absent from a store that
;; builds perl-boot0, whose disallowedReferences names it.
(define absent-script
  (add-text-to-store store "reference-specifier-absent-builder.sh"
                     "printf 'absent\\n' > \"$out\"\n"))
(define absent
  (derivation->output-path
   (derivation store "reference-specifier-absent" shell
               (list "-e" absent-script)
               #:sources (list shell absent-script))))
(assert (not (valid-path? store absent)) "the absent path is valid")

;; Under the store directory, but no store path: C++ isStorePath refuses a
;; slash after the store item's name.
(define below-store (string-append absent "/bin"))

;; The requisites of each output are the text and the shell.
(define middle
  (add-text-to-store store "reference-specifier-middle"
                     (string-append shell "\n") (list shell)))
(define builder
  (add-text-to-store store "reference-specifier-builder.sh"
                     "printf '%s %s\\n' \"$middle\" \"$out\" > \"$out\"\n"))

;; A derivation per case, named after it.
(define (specified name addressing attribute specifiers)
  (derivation store
              (string-append "reference-specifier-"
                             (string-map (lambda (c)
                                           (if (or (char-alphabetic? c)
                                                   (char-numeric? c))
                                               c
                                               #\-))
                                         name))
              shell (list "-e" builder)
              #:sources (list shell builder middle)
              #:addressing addressing
              #:env-vars `(("middle" . ,middle)
                           (,attribute . ,(string-join specifiers)))))

;; Build DRV, its build output captured: (built) or (failed MESSAGE STATUS),
;; consed to the output.
(define (attempt drv)
  (let* ((port (open-output-string))
         (result (parameterize ((current-build-output-port port))
                   (guard (c ((store-protocol-error? c)
                              (list 'failed (store-protocol-error-message c)
                                    (store-protocol-error-status c))))
                     (build-derivations store (list drv))
                     (list 'built)))))
    (cons (get-output-string port) result)))

(define (out-path drv addressing)
  (if (eq? addressing 'input)
      (derivation->output-path drv)
      (realised-output-path store drv "out")))

;; The build succeeds and its output is valid.
(define (builds name addressing attribute specifiers)
  (check name
         (lambda ()
           (let* ((drv (specified name addressing attribute specifiers))
                  (outcome (attempt drv)))
             (match-outcome outcome
               (lambda () (valid-path? store (out-path drv addressing)))
               (lambda (message status)
                 (format #t "  ~a: build failed: ~a (status ~a)~%"
                         name message status)
                 #f))))))

;; The build fails as a C++ build fails whose outputs registerOutputs
;; rejects: the trace "@ build-failed DRV - 1 MESSAGE", a protocol error
;; "build of ... failed" with status 1.
(define (fails name addressing attribute specifiers message)
  (check name
         (lambda ()
           (let* ((drv (specified name addressing attribute specifiers))
                  (outcome (attempt drv))
                  (output (car outcome)))
             (match-outcome outcome
               (lambda ()
                 (format #t "  ~a: the build succeeded~%" name)
                 #f)
               (lambda (text status)
                 (let ((traced (find (lambda (line)
                                       (and (string-prefix? "@ build-failed " line)
                                            (string-suffix? (string-append " - 1 " message)
                                                            line)))
                                     (string-split output #\newline))))
                   (unless traced
                     (format #t "  ~a: no trace of ~s in~%~a~%" name message output))
                   (unless (string-prefix? "build of " text)
                     (format #t "  ~a: error ~s~%" name text))
                   (unless (= 1 status)
                     (format #t "  ~a: status ~a~%" name status))
                   (and traced (string-prefix? "build of " text)
                        (= 1 status)))))))))

(define (match-outcome outcome built failed)
  (if (eq? 'built (cadr outcome))
      (built)
      (apply failed (cddr outcome))))

(define (invalid token)
  (string-append "derivation contains an invalid reference specifier `"
                 token "'"))

;; An absent store path is a specifier like any other (C++
;; parseReferenceSpecifiers, nix/libstore/build.cc).
(builds "disallowedReferences naming an absent path" 'input
        "disallowedReferences" (list absent))
(builds "allowedReferences naming an absent path" 'input
        "allowedReferences" (list absent middle "out"))
(builds "allowedRequisites naming an absent path" 'input
        "allowedRequisites" (list absent middle shell))
(builds "disallowedRequisites naming an absent path" 'input
        "disallowedRequisites" (list absent))
;; The ordinary outputs of a resolved goal, and the content outputs (C++
;; checkGoonixReferences, nix/libstore/build-ca.cc).
(builds "resolved: disallowedReferences naming an absent path" 'resolved
        "disallowedReferences" (list absent))
(builds "content: disallowedReferences naming an absent path" 'content
        "disallowedReferences" (list absent))

;; The specifiers still bound the references.
(define (refused reference)
  (lambda (path)
    (string-append "output (`" path "') is not allowed to refer to path `"
                   reference "'")))
(let* ((name "allowedReferences without the text")
       (drv (specified name 'input "allowedReferences" (list absent "out"))))
  (fails name 'input "allowedReferences" (list absent "out")
         ((refused middle) (derivation->output-path drv))))
(let* ((name "disallowedRequisites naming the shell")
       (drv (specified name 'input "disallowedRequisites" (list absent shell))))
  (fails name 'input "disallowedRequisites" (list absent shell)
         ((refused shell) (derivation->output-path drv))))

;; Neither a store path nor an output name.
(fails "disallowedReferences naming no store path" 'input
       "disallowedReferences" (list absent "bogus") (invalid "bogus"))
(fails "allowedRequisites naming a path below a store item" 'input
       "allowedRequisites" (list below-store middle shell) (invalid below-store))
(fails "resolved: allowedReferences naming no store path" 'resolved
       "allowedReferences" (list "/reference-specifier/absent" "out")
       (invalid "/reference-specifier/absent"))
(fails "content: disallowedReferences naming a path below a store item" 'content
       "disallowedReferences" (list below-store) (invalid below-store))

(close-connection store)
(if (null? failures)
    (display "reference specifiers as C++ reads them: PASS\n")
    (begin
      (format #t "FAIL: ~{~a~^, ~}~%" (reverse failures))
      (exit 1)))
