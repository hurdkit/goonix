;; The client side of ensure-path.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             ((guix serialization) #:select (write-file))
             ((guix base32) #:select (bytevector->nix-base32-string))
             ((gcrypt hash) #:select (port-sha256))
             (gnu packages bootstrap)
             (ice-9 format)
             (ice-9 ftw)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(define signal (getenv "ENSURE_SIGNAL"))
(%graft? #f)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

;; Call PROC with a connection of its own, which holds no roots of earlier
;; requests.
(define (with-connection proc)
  (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (set-build-options store #:offload? #f #:use-substitutes? #t
                       #:substitute-urls (%test-substitute-urls))
    (let ((result (guard (c ((store-protocol-error? c)
                             (store-protocol-error-message c)))
                    (proc store))))
      (close-connection store)
      result)))

;; A session's temporary roots are in a file, which goes with the session.
(define (no-session-left)
  (let ((directory (string-append (getenv "GUIX_STATE_DIRECTORY")
                                  "/temproots")))
    (let loop ((tries 100))
      (and (pair? (scandir directory
                           (lambda (name) (not (member name '("." ".."))))))
           (> tries 0)
           (begin (usleep 100000) (loop (- tries 1)))))))

(define (valid? path)
  (with-connection (lambda (store) (valid-path? store path))))

(define (make name)
  (with-connection
   (lambda (store)
     (let ((bash (add-to-store store "bash" #t "sha256"
                               (search-bootstrap-binary "bash"
                                                        (%current-system)))))
       (derivation store name bash
                   (list "-c" (string-append "echo run >> " signal "/" name
                                             "\necho one > $out\n"))
                   #:sources (list bash))))))

(define (built? name)
  (file-exists? (string-append signal "/" name)))

;; A substitute of the store item ITEM, whose references are REFERENCES.
(define (publish item references)
  (let* ((directory (%substitute-directory))
         (hash-part (store-path-hash-part item))
         (nar (string-append directory "/" hash-part ".nar")))
    (call-with-output-file nar
      (lambda (port) (write-file item port)))
    (call-with-output-file (string-append directory "/nix-cache-info")
      (lambda (port)
        (format port "StoreDir: ~a~%WantMassQuery: 0~%" (%store-prefix))))
    (call-with-output-file (string-append directory "/" hash-part ".narinfo")
      (lambda (port)
        (format port "StorePath: ~a
URL: ~a.nar
Compression: none
NarHash: sha256:~a
NarSize: ~a
References: ~a~%"
                item hash-part
                (bytevector->nix-base32-string
                 (call-with-input-file nar port-sha256))
                (stat:size (stat nar))
                (string-join (map basename references)))))))

;; Delete the derivation file of DRV, when there is to be a substitute for it
;; publish one first.
(define* (delete-derivation drv #:key substitute?)
  (let ((file (derivation-file-name drv)))
    (no-session-left)
    (when substitute?
      (publish file (with-connection
                     (lambda (store) (references store file)))))
    (with-connection (lambda (store) (delete-paths store (list file))))
    (expect (string-append (derivation-name drv) ": the file is gone")
            (not (file-exists? file)))))

(define (ensure path)
  (with-connection (lambda (store) (ensure-path store path) #t)))

(define (realised drv)
  (with-connection
   (lambda (store)
     (query-realised-output/direct store (derivation-file-name drv) "out"))))

(define (scenario name thunk)
  (catch #t thunk
    (lambda args (expect (format #f "~a: ~s" name args) #f))))

(scenario "a derivation which is there"
  (lambda ()
    (let ((drv (make "ensure-valid")))
      (expect "valid: ensured" (eq? #t (ensure (derivation-file-name drv))))
      (expect "valid: not built" (not (built? "ensure-valid")))
      (expect "valid: no output"
              (not (file-exists? (derivation->output-path drv))))
      (expect "valid: operation 82 names the output"
              (equal? (derivation->output-path drv) (realised drv))))))

(scenario "a derivation with a substitute"
  (lambda ()
    (let ((drv (make "ensure-substituted")))
      (delete-derivation drv #:substitute? #t)
      (expect "substituted: ensured"
              (eq? #t (ensure (derivation-file-name drv))))
      (expect "substituted: it is valid" (valid? (derivation-file-name drv)))
      (expect "substituted: not built" (not (built? "ensure-substituted"))))))

(scenario "operation 82 with a substitute"
  (lambda ()
    (let ((drv (make "ensure-queried")))
      (delete-derivation drv #:substitute? #t)
      (let ((answer (realised drv)))
        (expect "queried: the output is named"
                (or (equal? (derivation->output-path drv) answer)
                    (begin (format #t "  got ~s~%" answer) #f))))
      (expect "queried: the file is valid"
              (valid? (derivation-file-name drv)))
      (expect "queried: not built" (not (built? "ensure-queried"))))))

(scenario "a derivation with none"
  (lambda ()
    (let ((drv (make "ensure-none")))
      (delete-derivation drv)
      (let ((answer (ensure (derivation-file-name drv))))
        (expect "none: refused"
                (or (and (string? answer)
                         (->bool (string-contains
                                  answer "does not exist and cannot be created")))
                    (begin (format #t "  got ~s~%" answer) #f)))))))

(exit (if (zero? failures) 0 1))
