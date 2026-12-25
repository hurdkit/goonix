;; The client side of check-outputs.sh: --check of derivations whose outputs
;; are or are not there, in a daemon that check-outputs.sh started.
(use-modules (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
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

;; A derivation whose builder notes that it ran and writes "one" to each of
;; OUTPUTS.
(define* (make name #:key (outputs '("out")) (inputs '()) (substitutable? #t))
  (with-connection
   (lambda (store)
     (let ((bash (add-to-store store "bash" #t "sha256"
                               (search-bootstrap-binary "bash"
                                                        "x86_64-linux"))))
       (derivation store name bash
                   (list "-c" (string-append
                               "echo run >> " signal "/" name ".runs\n"
                               "for o in " (string-join outputs) "; do "
                               "eval echo one \\> \\$$o; done\n"))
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

(exit (if (zero? failures) 0 1))
