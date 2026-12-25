;; The client of own-failures.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define step (cadr (command-line)))
(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f
                   #:print-build-trace #f)

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define (script name text . options)
  (apply derivation store name shell (list "-c" text)
         #:sources (list shell) options))

;; What the daemon said while it built: a refused output is named there, another
;; failure in the answer to the request.
(define said (open-output-string))

(define drv
  (cond
   ((member step '("refused" "again"))
    (script "refused" "echo done > $out"))
   ((member step '("forbidden" "forbidden-again"))
    (script "forbidden" (string-append "echo " shell " > $out")
            #:disallowed-references (list shell)))
   (else
    ;; 8 MiB, past the daemon's limit; the builder lifts its own.
    (script "large" "ulimit -S -f hard
s=0123456789abcdef
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do s=$s$s; done
echo $s > $out"))))

(define outcome
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (parameterize ((current-build-output-port said))
      (build-derivations store (list drv)))
    'built))

(define log (get-output-string said))
(define remembered? (string-contains log "failed previously (cached)"))

(format #t "  ~a: ~s~%" step outcome)

(define (failed-because text)
  (and (not (eq? 'built outcome))
       (or (string-contains log text)
           (string-contains outcome text)
           (begin (format #t "  said: ~s~%" log) #f))))

(cond
 ((string=? step "refused")
  (expect "the build whose output is refused fails"
          (failed-because "refused by the test")))
 ((string=? step "again")
  (expect "it is not remembered as a failed build" (eq? 'built outcome)))
 ((string=? step "forbidden")
  (expect "an output which may not refer to what it does is refused"
          (failed-because "is not allowed to refer to path")))
 ((string=? step "forbidden-again")
  (expect "that is remembered as a failed build"
          (and remembered? (not (eq? 'built outcome)))))
 ((string=? step "large")
  (expect "a build whose output cannot be copied fails"
          (failed-because "cannot copy build output")))
 ((string=? step "large-again")
  (expect "it is built once there is room" (eq? 'built outcome))))
(exit (if (zero? failures) 0 1))
