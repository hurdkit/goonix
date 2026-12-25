;; What a daemon keeps when it is not told: see collector-keep.sh.  Each failed
;; case is printed, and the script fails at the end if there is any.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (ice-9 match) (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define work (getenv "KEEP_WORK"))
(define store-directory (getenv "NIX_STORE_DIR"))
(define state (getenv "GUIX_STATE_DIRECTORY"))

;; PROC's result on a connection of its own, or the daemon's error message.
(define (on-store proc)
  (let* ((store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
         (result (guard (c ((store-protocol-error? c)
                            (store-protocol-error-message c)))
                   (proc store))))
    (false-if-exception (close-connection store))
    result))

;; The machine's own shell may lie outside the store, where no builder may be.
(define shell
  (on-store
   (lambda (store)
     (add-to-store store "bash" #t "sha256"
                   (search-bootstrap-binary "bash" (%current-system))))))

;; A builder that the derivation names and its output does not: what stands for
;; a downloaded source.
(define (build name)
  (match (on-store
          (lambda (store)
            (let* ((source (add-text-to-store store (string-append name ".sh")
                                              "echo built > \"$out\"\n"))
                   (drv (derivation store name shell (list source)
                                    #:sources (list shell source))))
              (build-derivations store (list drv))
              (list source (derivation-file-name drv)
                    (derivation->output-path drv)))))
    ((source drv out) (list source drv out))
    (other (error "cannot build" name other))))

(define rooted (build "keep-rooted"))
(define unused (build "keep-unused"))
;; A derivation that was never built: its output is not there to keep it.
(define unbuilt
  (on-store (lambda (store)
              (derivation-file-name
               (derivation store "keep-unbuilt" shell
                           (list "-c" "echo built > \"$out\"")
                           #:sources (list shell))))))

;; Not the test's daemon: stop before anything is collected.
(match unused
  ((_ _ out)
   (unless (and (string=? (dirname store-directory) (dirname work))
                (string-prefix? (string-append store-directory "/") out))
     (error "not the test's own store" store-directory out))))

(symlink (list-ref rooted 2) (string-append state "/gcroots/rooted"))
;; The workers of those connections are gone, and their temporary roots with
;; them, before anything is listed.
(sleep 1)

(define failures 0)
(define (check what pass? got)
  (unless pass?
    (set! failures (+ failures 1))
    (format #t "FAIL ~a: ~s~%" what got)))
(define (intact? item)
  (and (file-exists? item)
       (eq? #t (on-store (lambda (store) (valid-path? store item))))))

(let ((dead (on-store dead-paths)))
  (check "dead paths are listed" (list? dead) dead)
  (when (list? dead)
    (for-each (lambda (item)
                (check "what a rooted output was built from is not dead"
                       (not (member item dead)) item))
              rooted)
    (for-each (lambda (item)
                (check "what nothing keeps is dead" (member item dead) item))
              (cons unbuilt unused))))
(let ((deleted (on-store (lambda (store)
                           (call-with-values (lambda () (collect-garbage store))
                             (lambda (deleted freed) deleted))))))
  (check "the collection runs" (list? deleted) deleted))
(for-each (lambda (item)
            (check "it outlives the collection" (intact? item) item))
          rooted)
(for-each (lambda (item)
            (check "the rest is gone" (not (file-exists? item)) item))
          (cons unbuilt unused))

(format #t "collector-keep: ~a failed~%" failures)
(when (zero? failures)
  (display "collector-keep: PASS\n"))
(exit (if (zero? failures) 0 1))
