;; The walk to the roots through paths that keep one another: see
;; collector-cycle.sh.  Each failed case is printed, and the script fails at the
;; end if there is any.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (ice-9 match) (srfi srfi-1) (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define work (getenv "CYCLE_WORK"))
(define store-directory (getenv "NIX_STORE_DIR"))
(define state (getenv "GUIX_STATE_DIRECTORY"))
(define database
  (string-append (getenv "GUIX_DATABASE_DIRECTORY") "/db.sqlite"))

;; PROC's result on a connection of its own, the daemon's error message, or
;; 'no-answer when the daemon is gone.
(define (on-store proc)
  (guard (c (#t 'no-answer))
    (let* ((store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
           (result (guard (c ((store-protocol-error? c)
                              (store-protocol-error-message c)))
                     (proc store))))
      (false-if-exception (close-connection store))
      result)))

(define (text name)
  (on-store (lambda (store) (add-text-to-store store name name))))

(define failures 0)
(define (check what pass? got)
  (unless pass?
    (set! failures (+ failures 1))
    (format #t "FAIL ~a: ~s~%" what got)))
(define (refused? result part)
  (and (string? result) (string-contains result part) #t))
(define (intact? item)
  (and (file-exists? item)
       (eq? #t (on-store (lambda (store) (valid-path? store item))))))
(define (root name item)
  (symlink item (string-append state "/gcroots/" name)))
(define (collect)
  (on-store (lambda (store)
              (call-with-values (lambda () (collect-garbage store))
                (lambda (deleted freed) deleted)))))
(define (own-store! item)
  ;; Not the test's daemon: stop before anything is collected.
  (unless (and (string=? (dirname store-directory) (dirname work))
               (string? item)
               (string-prefix? (string-append store-directory "/") item))
    (error "not the test's own store" store-directory item)))

;; The listings answer, and tell DEAD from LIVE.
(define (check-listings dead-items live-items)
  (let ((dead (on-store dead-paths)))
    (check "the dead paths are listed" (list? dead) dead)
    (when (list? dead)
      (for-each (lambda (item) (check "a dead path is dead" (member item dead) item))
                dead-items)
      (for-each (lambda (item)
                  (check "a live path is not dead" (not (member item dead)) item))
                live-items)))
  (let ((live (on-store live-paths)))
    (check "the live paths are listed" (list? live) live)
    (when (list? live)
      (for-each (lambda (item) (check "a live path is live" (member item live) item))
                live-items)
      (for-each (lambda (item)
                  (check "a dead path is not live" (not (member item live)) item))
                dead-items))))

;; Derivations and their outputs, which keep one another, and a derivation
;; that was never built, whose output is not there to keep it.  A derivation
;; with two outputs, one of them rooted, keeps the other through the cycle they
;; make.
(define (keep-case)
  ;; The machine's own shell may lie outside the store, where no builder may be.
  (define shell
    (on-store
     (lambda (store)
       (add-to-store store "bash" #t "sha256"
                     (search-bootstrap-binary "bash" (%current-system))))))
  (define (build name)
    (match (on-store
            (lambda (store)
              (let ((drv (derivation store name shell
                                     (list "-c" "echo built > \"$out\"")
                                     #:sources (list shell))))
                (build-derivations store (list drv))
                (list (derivation-file-name drv)
                      (derivation->output-path drv)))))
      ((drv out) (cons drv out))
      (other (error "cannot build" name other))))
  (define unused (build "cycle-unused"))
  (define by-output (build "cycle-rooted-output"))
  (define by-derivation (build "cycle-rooted-derivation"))
  (define unbuilt
    (on-store (lambda (store)
                (derivation-file-name
                 (derivation store "cycle-unbuilt" shell
                             (list "-c" "echo built > \"$out\"")
                             #:sources (list shell))))))
  ;; The walk from this derivation takes its outputs in order.  It comes to
  ;; the output without a root first, leaves it again for the cycle, and only
  ;; then finds the root: that output is live all the same.  The names are
  ;; tried until the paths sort so that the derivation is walked first.
  (define (two-outputs n)
    (on-store
     (lambda (store)
       (let* ((drv (derivation store (format #f "cycle-two-outputs-~a" n)
                               shell
                               (list "-c" "echo built > \"$out\"; \
echo built > \"$lib\"")
                               #:sources (list shell)
                               #:outputs '("out" "lib")))
              (outputs (sort (list (derivation->output-path drv "out")
                                   (derivation->output-path drv "lib"))
                             string<?)))
         (and (string<? (derivation-file-name drv) (car outputs))
              (begin
                (build-derivations store (list drv))
                (cons (derivation-file-name drv) outputs)))))))
  (define split
    (let loop ((n 0))
      (match (two-outputs n)
        (#f (if (< n 100) (loop (+ n 1)) (error "no names sort so")))
        ((and paths (_ _ _)) paths)
        (other (error "cannot build two outputs" other)))))
  (root "second-output" (list-ref split 2))
  (own-store! (cdr unused))
  (own-store! unbuilt)
  (root "output" (cdr by-output))
  (root "derivation" (car by-derivation))
  ;; The workers of those connections are gone, and their temporary roots with
  ;; them, before anything is listed.
  (sleep 1)
  (let ((dead (list (car unused) (cdr unused) unbuilt))
        (live (append split
                      (list (car by-output) (cdr by-output)
                            (car by-derivation) (cdr by-derivation)))))
    (check-listings dead live)
    (let ((deleted (collect)))
      (check "the collection ends" (list? deleted) deleted))
    (for-each (lambda (item)
                (check "a dead pair is gone" (not (file-exists? item)) item))
              dead)
    (for-each (lambda (item) (check "a live path is intact" (intact? item) item))
              live)))

;; Paths that name one another, written into the database: neither daemon
;; registers them.
(define (refs-case)
  (define (refer! referrer reference)
    (unless (zero? (system* "sqlite3" "-cmd" ".timeout 10000" database
                            (format #f "insert into Refs(referrer, reference) \
select a.id, b.id from ValidPaths a, ValidPaths b \
where a.path = '~a' and b.path = '~a';" referrer reference)))
      (error "sqlite3 failed")))
  ;; A and B name each other, and R, which is rooted, names A too.  A comes
  ;; first in a walk and B before R among its referrers, so the walk from A
  ;; leaves B for the cycle before it finds R: B is live all the same.
  (define-values (a b r)
    (apply values (sort (map text '("cycle-one" "cycle-two" "cycle-three"))
                        string<?)))
  (define e (text "cycle-dead-one"))
  (define f (text "cycle-dead-two"))
  (own-store! f)
  (refer! b a)
  (refer! a b)
  (refer! r a)
  (refer! e f)
  (refer! f e)
  (root "referrer" r)
  (sleep 1)
  (check-listings (list e f) (list a b r))
  (let ((result (on-store (lambda (store) (delete-paths store (list b))))))
    (check "a live path of a cycle is not deleted by name"
           (refused? result "still alive") result))
  (check "it is intact" (intact? b) b)
  (when (getenv "CYCLE_COLLECT")
    (let ((result (collect)))
      (check "a collection of paths that name one another ends"
             (refused? result "cycle detected") result))
    (for-each (lambda (item) (check "neither is deleted" (intact? item) item))
              (list e f a b r))))

(match (getenv "CYCLE_CASE")
  ("keep" (keep-case))
  ("refs" (refs-case)))
(format #t "collector-cycle ~a: ~a failed~%" (getenv "CYCLE_CASE") failures)
(exit (if (zero? failures) 0 1))
