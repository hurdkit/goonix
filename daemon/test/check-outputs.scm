;; The client side of check-outputs.sh: --check of derivations whose outputs
;; are or are not there, in a daemon that check-outputs.sh started.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             ((gcrypt hash) #:select (sha256))
             (gnu packages bootstrap)
             ((guix ca records)
              #:select (build-graph-records build-graph-expression))
             (rnrs bytevectors)
             (ice-9 match)
             (ice-9 textual-ports)
             (ice-9 format)
             (srfi srfi-1)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define signal (getenv "CHECK_SIGNAL"))
(%graft? #f)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

;; Call PROC with a connection of its own, which holds no roots of earlier
;; requests.
(define* (with-connection proc #:key substitutes?)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:offload? #f #:use-substitutes? substitutes?
                       #:substitute-urls (%test-substitute-urls))
    (let ((result (proc store)))
      (close-connection store)
      result)))

(define (runs name)
  (let ((file (string-append signal "/" name ".runs")))
    (if (file-exists? file)
        (length (string-split
                 (string-trim-right (call-with-input-file file get-string-all))
                 #\newline))
        0)))

;; A derivation whose builder notes that it ran and runs TEXT; "one" is written
;; to each of OUTPUTS by default.
(define* (make name #:key (outputs '("out")) (inputs '()) (substitutable? #t)
               (text (string-append
                      "for o in " (string-join outputs) "; do "
                      "eval echo one \\> \\$$o; done\n")))
  (with-connection
   (lambda (store)
     (let ((bash (add-to-store store "bash" #t "sha256"
                               (search-bootstrap-binary "bash"
                                                        (%current-system)))))
       (derivation store name bash
                   (list "-c" (string-append
                               "echo run >> " signal "/" name ".runs\n" text))
                   #:inputs (map derivation-input inputs)
                   #:sources (list bash)
                   #:outputs outputs
                   #:substitutable? substitutable?)))))

;; #t, or what the daemon said.
(define* (realise drv #:key (mode (build-mode normal)) substitutes?)
  (with-connection
   (lambda (store)
     (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
       (build-derivations store (list drv) mode)
       #t))
   #:substitutes? substitutes?))

(define* (check drv #:key substitutes?)
  (realise drv #:mode (build-mode check) #:substitutes? substitutes?))

(define (output drv . name)
  (apply derivation->output-path drv name))

(define (valid? path)
  (with-connection (lambda (store) (valid-path? store path))))

;; The connections that built PATH hold it only until the daemon has seen them
;; close.
(define (delete path)
  (let loop ((tries 100))
    (with-connection (lambda (store)
                       (false-if-exception (delete-paths store (list path)))))
    (when (and (file-exists? path) (> tries 0))
      (usleep 100000)
      (loop (- tries 1)))))

(define (refused? answer drv)
  (and (string? answer)
       (->bool (string-contains
                answer
                (string-append
                 "`" (derivation-file-name drv) "' is missing outputs; "
                 "build it normally before using `--check'")))))

(define (scenario name thunk)
  (catch #t thunk
    (lambda args (expect (format #f "~a: ~s" name args) #f))))

(scenario "nothing built"
  (lambda ()
    (let* ((input (make "check-input"))
           (drv (make "check-unbuilt" #:inputs (list input))))
      (expect "nothing built: refused" (refused? (check drv) drv))
      (expect "nothing built: the builder did not run"
              (zero? (runs "check-unbuilt")))
      (expect "nothing built: nor did the input's" (zero? (runs "check-input")))
      (expect "nothing built: no output"
              (not (file-exists? (output drv)))))))

(scenario "one output gone"
  (lambda ()
    (let ((drv (make "check-partly" #:outputs '("out" "lib"))))
      (expect "one output gone: built first" (eq? #t (realise drv)))
      (expect "one output gone: all there, the check succeeds"
              (eq? #t (check drv)))
      (delete (output drv "lib"))
      (expect "one output gone: deleted" (not (valid? (output drv "lib"))))
      (expect "one output gone: refused" (refused? (check drv) drv))
      (expect "one output gone: no third run" (= 2 (runs "check-partly")))
      (expect "one output gone: it stays gone"
              (not (file-exists? (output drv "lib")))))))

(scenario "substituted"
  (lambda ()
    (let ((drv (make "check-substituted")))
      (expect "substituted: built first" (eq? #t (realise drv)))
      (delete (output drv))
      (with-derivation-substitute drv "one\n"
        (expect "substituted: without substitutes, refused"
                (refused? (check drv) drv))
        (expect "substituted: with them, fetched and compared"
                (eq? #t (check drv #:substitutes? #t))))
      (expect "substituted: built to compare" (= 2 (runs "check-substituted")))
      (expect "substituted: the output is there" (valid? (output drv))))))

(scenario "no substitute to be had"
  (lambda ()
    (let ((drv (make "check-unsubstituted")))
      (expect "no substitute: refused"
              (refused? (check drv #:substitutes? #t) drv))
      (expect "no substitute: the builder did not run"
              (zero? (runs "check-unsubstituted"))))))

(scenario "not substitutable"
  (lambda ()
    (let ((drv (make "check-local" #:substitutable? #f)))
      (with-derivation-substitute drv "one\n"
        (expect "not substitutable: refused"
                (refused? (check drv #:substitutes? #t) drv)))
      (expect "not substitutable: no output"
              (not (file-exists? (output drv)))))))

;; Each output holds the paths of both, one character in a line, so that the
;; daemon cannot find them there, as in a compressed manual page.  In the
;; sandbox the builder has the real paths, in a check too.  Without it a check
;; builds elsewhere, and cannot tell this from a difference.
(when (string=? (getenv "CHECK_MODE") "sandboxed")
  (scenario "hidden paths"
    (lambda ()
      (let ((drv (make "check-hidden" #:outputs '("out" "lib")
                       #:text (string-append
                               "for o in $out $lib; do\n"
                               "  for p in $out $lib; do\n"
                               "    for ((i = 0; i < ${#p}; i++)); do\n"
                               "      echo ${p:i:1}\n"
                               "    done\n"
                               "  done > $o\n"
                               "done\n"))))
        (expect "hidden paths: built first" (eq? #t (realise drv)))
        (let ((answer (check drv)))
          (unless (eq? #t answer) (format #t "~a~%" answer))
          (expect "hidden paths: the check finds no difference"
                  (eq? #t answer)))
        (expect "hidden paths: built to compare" (= 2 (runs "check-hidden")))
        (expect "hidden paths: the outputs are there"
                (and (valid? (output drv)) (valid? (output drv "lib"))))))))

(scenario "differs"
  (lambda ()
    (let* ((drv (make "check-differs"
                      #:text (string-append "while read -r line; do echo $line; "
                                            "done < " signal
                                            "/check-differs.runs > $out\n")))
           (contents (lambda ()
                       (call-with-input-file (output drv) get-string-all))))
      (expect "differs: built first" (eq? #t (realise drv)))
      (let ((answer (check drv)))
        (expect "differs: the check says so"
                (and (string? answer)
                     (->bool (string-contains answer
                                              "may not be deterministic")))))
      (expect "differs: the output is as it was"
              (string=? "run\n" (contents))))))

;; A content-addressed derivation whose builder notes that it ran and runs
;; TEXT; "one" is written by default.  HASH is the declared one, if any.
(define* (make-content name #:key (inputs '()) hash
                       (text "echo one > $out\n"))
  (with-connection
   (lambda (store)
     (let ((bash (add-to-store store "bash" #t "sha256"
                               (search-bootstrap-binary "bash"
                                                        (%current-system)))))
       (derivation store name bash
                   (list "-c" (string-append
                               "echo run >> " signal "/" name ".runs\n" text))
                   #:inputs (map derivation-input inputs)
                   #:env-vars (map (lambda (input)
                                     (cons "input" (output input)))
                                   inputs)
                   #:sources (list bash)
                   #:addressing 'content
                   #:hash hash #:hash-algo (and hash 'sha256))))))

(define one (sha256 (string->utf8 "one\n")))

(define (chosen drv)
  (with-connection
   (lambda (store) (realised-output-path store drv "out"))))

;; What the daemon answers to a check of DRV, and the lines it sends.
(define (check/lines drv)
  (let* ((port (open-output-string))
         (answer (parameterize ((current-build-output-port port))
                   (check drv))))
    (values answer (string-split (get-output-string port) #\newline))))

(define (says-not-reproducible? line)
  (and (string-prefix? "goonix: `" line)
       (->bool (string-contains line "is not reproducible"))))

;; The resolved derivation of DRV, which has been built, as the record of its
;; result names it.  A choice is recorded for DRV, not for this one.
(define (resolved drv)
  (let ((result (chosen drv)))
    (with-connection
     (lambda (store)
       (read-derivation-from-file
        (any (match-lambda
               ((_ file _ path . _) (and (string=? path result) file)))
             (build-graph-records store (derivation-file-name drv))))))))

;; The text of a builder whose output holds one line for every run of the
;; builder NAME so far.
(define (counting name)
  (string-append "while read -r line; do echo $line; done < "
                 signal "/" name ".runs > $out\n"))

(scenario "content, nothing built"
  (lambda ()
    (let* ((input (make-content "check-ca-input"))
           (drv (make-content "check-ca-unbuilt" #:inputs (list input))))
      (expect "content, nothing built: refused" (refused? (check drv) drv))
      (expect "content, nothing built: no builder ran"
              (zero? (+ (runs "check-ca-unbuilt")
                        (runs "check-ca-input")))))))

(scenario "declared, nothing built"
  (lambda ()
    (let ((drv (make-content "check-ca-declared-unbuilt" #:hash one)))
      (expect "declared, nothing built: refused" (refused? (check drv) drv))
      (expect "declared, nothing built: the builder did not run"
              (zero? (runs "check-ca-declared-unbuilt"))))))

(scenario "content built"
  (lambda ()
    (let ((drv (make-content "check-ca-built")))
      (expect "content built: built first" (eq? #t (realise drv)))
      (call-with-values (lambda () (check/lines drv))
        (lambda (answer lines)
          (expect "content built: the check succeeds" (eq? #t answer))
          (expect "content built: nothing differs"
                  (not (any says-not-reproducible? lines)))))
      (let ((path (chosen drv)))
        (delete path)
        (expect "content collected: deleted" (not (valid? path))))
      (expect "content collected: a choice is enough" (eq? #t (check drv)))
      (expect "content collected: built to compare"
              (= 3 (runs "check-ca-built"))))))

(scenario "content differs"
  (lambda ()
    (let ((drv (make-content "check-ca-differs"
                             #:text (counting "check-ca-differs"))))
      (expect "content differs: built first" (eq? #t (realise drv)))
      (call-with-values (lambda () (check/lines drv))
        (lambda (answer lines)
          (expect "content differs: the check succeeds" (eq? #t answer))
          (expect "content differs: the daemon says so in a line of its own"
                  (any says-not-reproducible? lines))
          (expect "content differs: no build is called failed"
                  (not (any (lambda (line)
                              (string-prefix? "@ build-failed" line))
                            lines))))))))

(scenario "declared output"
  (lambda ()
    (let ((drv (make-content "check-ca-declared" #:hash one)))
      (expect "declared output: built first" (eq? #t (realise drv)))
      (expect "declared output: there, the check runs through"
              (eq? #t (check drv)))
      (delete (output drv))
      (expect "declared output: deleted" (not (valid? (output drv))))
      (with-derivation-substitute drv "one\n"
        (expect "declared output: gone, without substitutes refused"
                (refused? (check drv) drv))
        (expect "declared output: with them, fetched and compared"
                (eq? #t (check drv #:substitutes? #t))))
      (expect "declared output: built to compare"
              (= 3 (runs "check-ca-declared"))))))

(scenario "resolved, checked by itself"
  (lambda ()
    (let* ((input (make-content "check-ca-resolved-input"))
           (drv (make-content "check-ca-resolved" #:inputs (list input))))
      (expect "resolved: built first, through the original"
              (eq? #t (realise drv)))
      (let ((by-itself (resolved drv)))
        (expect "resolved: a derivation of its own"
                (not (string=? (derivation-file-name by-itself)
                               (derivation-file-name drv))))
        (call-with-values (lambda () (check/lines by-itself))
          (lambda (answer lines)
            (expect "resolved: the check succeeds" (eq? #t answer))
            (expect "resolved: nothing differs"
                    (not (any says-not-reproducible? lines)))))
        (delete (chosen drv))
        (expect "resolved, collected: the record is enough"
                (eq? #t (check by-itself)))
        (expect "resolved: built to compare"
                (= 3 (runs "check-ca-resolved")))))))

(scenario "resolved, differs"
  (lambda ()
    (let* ((input (make-content "check-ca-moved-input"))
           (drv (make-content "check-ca-moved" #:inputs (list input)
                              #:text (counting "check-ca-moved"))))
      (expect "resolved, differs: built first" (eq? #t (realise drv)))
      (let* ((built (chosen drv))
             (by-itself (resolved drv)))
        ;; The second check has the first one's record beside it.
        (for-each
         (lambda (which)
           (call-with-values (lambda () (check/lines by-itself))
             (lambda (answer lines)
               (expect (string-append "resolved, differs: " which
                                      " check succeeds")
                       (eq? #t answer))
               ;; With the result of the build, from its record or from a
               ;; choice taken from that record, never with a check's.
               (for-each (lambda (line)
                           (when (says-not-reproducible? line)
                             (format #t "~a~%" line)))
                         lines)
               (expect (string-append "resolved, differs: " which
                                      " check says so")
                       (any (lambda (line)
                              (and (says-not-reproducible? line)
                                   (->bool (string-contains
                                            line
                                            (string-append " is `" built "' ")))))
                            lines)))))
         '("first" "second"))))))

;; Every record of DRV's build graph: (hash derivation output path . rest).
;; A daemon gives those of a content derivation only once it has a choice.
(define (records drv)
  (with-connection
   (lambda (store)
     (build-graph-records store (derivation-file-name drv)))))

;; The paths which the build graph of DRV names as its choices.  The query
;; makes none and repairs none.
(define (named-choices drv)
  (let ((file (derivation-file-name drv)))
    (with-connection
     (lambda (store)
       (match (build-graph-expression store file)
         (('goonix-records 1 _ ... ('choices triples))
          (filter-map (match-lambda
                        ((derivation _ path)
                         (and (string=? derivation file) path)))
                      triples)))))))

;; The text of a builder whose output is the word of the file NAME.value.
(define (saying name)
  (string-append "read -r word < " signal "/" name
                 ".value; echo $word > $out\n"))

(define (say name word)
  (call-with-output-file (string-append signal "/" name ".value")
    (lambda (port) (format port "~a~%" word))))

;; Check DRV: it has to succeed and to say that it differs from PATH.
(define (check/against what drv path)
  (call-with-values (lambda () (check/lines drv))
    (lambda (answer lines)
      (for-each (lambda (line)
                  (when (says-not-reproducible? line)
                    (format #t "~a~%" line)))
                lines)
      (expect (string-append what ": succeeds") (eq? #t answer))
      (expect (string-append what ": differs from what was built")
              (any (lambda (line)
                     (and (says-not-reproducible? line)
                          (->bool (string-contains
                                   line (string-append " is `" path "' ")))))
                   lines)))))

(scenario "resolved, served after a check"
  (lambda ()
    (let* ((input (make-content "check-ca-served-input"))
           (drv (make-content "check-ca-served" #:inputs (list input))))
      (expect "served: built first" (eq? #t (realise drv)))
      (let ((built (chosen drv))
            (by-itself (resolved drv)))
        (expect "served: no records before the check"
                (null? (records by-itself)))
        (expect "served: the check succeeds" (eq? #t (check by-itself)))
        (expect "served: then they name what was built"
                (member built (map fourth (records by-itself))))))))

(scenario "resolved, built again"
  (lambda ()
    (let* ((input (make-content "check-ca-again-input"))
           (drv (make-content "check-ca-again" #:inputs (list input)
                              #:text (saying "check-ca-again"))))
      (say "check-ca-again" "one")
      (expect "built again: built first" (eq? #t (realise drv)))
      (let ((old (chosen drv)))
        (delete old)
        (say "check-ca-again" "two")
        (expect "built again: built once more" (eq? #t (realise drv)))
        (let ((new (chosen drv))
              (by-itself (resolved drv)))
          (expect "built again: another result" (not (string=? old new)))
          ;; The builder gives what was collected, not what is used now.
          (say "check-ca-again" "one")
          (check/against "built again, checked" by-itself new))))))

;; A check after what was built has been collected, and once more: the first
;; one's own result is there then, and is not what was built.  TARGET takes
;; the derivation, once built, to the one to check.
(define (checked-twice what name target inputs?)
  (scenario what
    (lambda ()
      (let ((drv (make-content
                  name
                  #:inputs (if inputs?
                               (list (make-content
                                      (string-append name "-input")))
                               '())
                  #:text (saying name))))
        (say name "one")
        (expect (string-append what ": built first") (eq? #t (realise drv)))
        (let ((built (chosen drv))
              (checked (target drv)))
          (delete built)
          (say name "two")
          (check/against (string-append what ", first check") checked built)
          (check/against (string-append what ", second check")
                         checked built)
          (expect (string-append what ": no check's result is the choice")
                  (every (lambda (path) (string=? path built))
                         (named-choices checked))))))))

(checked-twice "collected" "check-ca-twice" (lambda (drv) drv) #t)
(checked-twice "collected, no inputs" "check-ca-twice-alone"
               (lambda (drv) drv) #f)
(checked-twice "collected, resolved" "check-ca-twice-resolved" resolved #t)

;; A build takes any valid result, a check's too, once what it had chosen is
;; collected, and a later check compares with what the build took.
(define (built-after-check what name inputs?)
  (scenario what
    (lambda ()
      (let ((drv (make-content
                  name
                  #:inputs (if inputs?
                               (list (make-content
                                      (string-append name "-input")))
                               '())
                  #:text (saying name))))
        (say name "one")
        (expect (string-append what ": built first") (eq? #t (realise drv)))
        (let ((built (chosen drv)))
          (delete built)
          (say name "two")
          (check/against (string-append what ", checked") drv built)
          (expect (string-append what ": built again") (eq? #t (realise drv)))
          (expect (string-append what ": without running the builder")
                  (= 2 (runs name)))
          (let ((taken (chosen drv)))
            (expect (string-append what ": the check's result is taken")
                    (and (not (string=? taken built)) (valid? taken)))
            (say name "three")
            (check/against (string-append what ", checked after") drv
                           taken)))))))

(built-after-check "build after a check" "check-ca-taken" #t)
(built-after-check "build after a check, no inputs" "check-ca-taken-alone" #f)

;; Asking for the output is neither: it must not make a check's result what
;; the next check compares with.
(scenario "asked between two checks"
  (lambda ()
    (let ((drv (make-content "check-ca-asked"
                             #:inputs (list (make-content
                                             "check-ca-asked-input"))
                             #:text (saying "check-ca-asked"))))
      (say "check-ca-asked" "one")
      (expect "asked: built first" (eq? #t (realise drv)))
      (let ((built (chosen drv)))
        (delete built)
        (say "check-ca-asked" "two")
        (check/against "asked, first check" drv built)
        (expect "asked: the check has left the choice"
                (equal? (named-choices drv) (list built)))
        (expect "asked: the answer is the check's result"
                (not (string=? (chosen drv) built)))
        (expect "asked: which is not made the choice"
                (every (lambda (path) (string=? path built))
                       (named-choices drv)))
        (check/against "asked, second check" drv built)))))

;; A question goes down to the inputs it has to resolve, and is none there
;; either.
(scenario "asked one level down"
  (lambda ()
    (let* ((input (make-content "check-ca-below-input"
                                #:text (saying "check-ca-below-input")))
           (drv (make-content "check-ca-below" #:inputs (list input))))
      (say "check-ca-below-input" "one")
      (expect "below: built first" (eq? #t (realise drv)))
      (let ((built (chosen input)))
        (delete (chosen drv))
        (delete built)
        (say "check-ca-below-input" "two")
        (check/against "below, first check" input built)
        ;; It has to resolve the input, and there is nothing to answer.
        (expect "below: the derivation has no valid output"
                (not (false-if-exception (chosen drv))))
        (check/against "below, second check" input built)))))

(exit (if (zero? failures) 0 1))
