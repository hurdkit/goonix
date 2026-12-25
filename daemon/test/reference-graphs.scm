;; The client side of reference-graphs.sh.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 format)
             (srfi srfi-34))

(setvbuf (current-output-port) 'line)
(%graft? #f)

(define failures 0)

(define (expect what ok?)
  (unless ok? (set! failures (+ failures 1)))
  (format #t "~a ~a~%" (if ok? "PASS" "FAIL") what))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:offload? #f #:use-substitutes? #f)

(define bash
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define (item name)
  (string-append (%store-prefix) "/00000000000000000000000000000000-" name))

;; Build a derivation which asks for the graph FIELDS and copies the file
;; "graph" to its output.  Return the output, or what the daemon said.
(define (graph name fields)
  (let* ((drv (derivation store name bash
                          '("-c" "while read -r line; do echo $line; done < graph > $out")
                          #:sources (list bash)
                          #:env-vars `(("exportReferencesGraph" . ,fields))))
         (log (open-output-string)))
    (guard (c ((store-protocol-error? c)
               (cons 'failed (string-append (store-protocol-error-message c)
                                            "\n" (get-output-string log)))))
      (parameterize ((current-build-output-port log))
        (build-derivations store (list drv)))
      (cons 'built (derivation->output-path drv)))))

(define (refused name fields words)
  (let ((answer (graph name fields)))
    (expect name (or (and (eq? 'failed (car answer))
                          (->bool (string-contains (cdr answer) words)))
                     (begin (format #t "  got ~s~%" answer) #f)))))

(refused "odd" "graph" "odd number of tokens in `exportReferencesGraph'")
(refused "outside" "graph /etc/passwd"
         "`exportReferencesGraph' contains a non-store path `/etc/passwd'")
(refused "invalid" (string-append "graph " (item "none"))
         (string-append "`exportReferencesGraph' contains an invalid path `"
                        (item "none") "'"))

(let ((answer (graph "valid" (string-append "graph " bash))))
  (expect "valid: the graph names the path"
          (and (eq? 'built (car answer))
               (->bool (string-contains
                        (call-with-input-file (cdr answer)
                          (@ (ice-9 textual-ports) get-string-all))
                        bash)))))

(exit (if (zero? failures) 0 1))
