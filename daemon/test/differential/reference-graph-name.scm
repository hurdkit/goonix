;; Regression: each file name of exportReferencesGraph is checked as a store
;; name, as C++ startBuilder does with checkStoreName.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap)
             (ice-9 textual-ports)
             (srfi srfi-13)
             (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define shell
  (add-to-store store "bash" #t "sha256"
                (search-bootstrap-binary "bash" (%current-system))))

(define item (add-text-to-store store "item" "referred to"))

;; A build whose graph of ITEM is in the file FILE, which it copies out.
(define (graph-build file)
  (derivation store "reference-graph" shell
              (list "-c" (string-append "read -r line < " file
                                        "; echo \"$line\" > $out"))
              #:env-vars `(("exportReferencesGraph"
                            . ,(string-append file " " item)))
              #:sources (list shell item)))

(define good (graph-build "graph"))
(build-derivations store (list good))
(assert (string=? (string-append item "\n")
                  (call-with-input-file (derivation->output-path good)
                    get-string-all))
        "the builder did not get its graph")

(define log (open-output-string))
(define refused
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (parameterize ((current-build-output-port log))
      (build-derivations store (list (graph-build "graph@"))))
    #f))
(assert refused "a graph file name that is no store name was accepted")
(assert (string-contains (string-append refused (get-output-string log))
                         "invalid character")
        (string-append "another failure: " refused (get-output-string log)))
(close-connection store)
(display "reference graph names checked: PASS\n")
