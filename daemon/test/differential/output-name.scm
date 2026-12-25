;; Regression: each output name of a derivation is part of a store path name,
;; checked at registration, as C++ makeStorePath does with checkStoreName.
(use-modules ((guix utils) #:select (%current-system))
             (guix store)
             (gcrypt hash)
             (guix base16)
             (rnrs bytevectors)
             (srfi srfi-13)
             (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)

(define (quoted . fields)
  (string-append "("
                 (string-join (map (lambda (field)
                                     (string-append "\"" field "\""))
                                   fields)
                              ",")
                 ")"))

;; The text of a derivation with the one output OUTPUT.
(define (derivation-text output algorithm hash environment)
  (let ((path (string-append (%store-prefix) "/x")))
    (string-append "Derive([" (quoted output path algorithm hash) "],[],[],"
                   "\"" (%current-system) "\",\"/bin/sh\",[],["
                   (string-join (cons (quoted output path)
                                      (map (lambda (pair)
                                             (quoted (car pair) (cdr pair)))
                                           environment))
                                ",")
                   "])")))

(define (check-refused output algorithm hash environment)
  (let ((result
         (guard (c ((store-protocol-error? c)
                    (store-protocol-error-message c)))
           (add-text-to-store store "probe.drv"
                              (derivation-text output algorithm hash
                                               environment))
           #f)))
    (assert (and result (string-contains result "invalid character"))
            (format #f "output ~s: expected an invalid name, got ~s"
                    output result))))

(define digest
  (bytevector->base16-string (sha256 (string->utf8 "content"))))

(check-refused "a@" "" "" '())
(check-refused "a/b" "" "" '())
;; A fixed output of an addressed derivation is named by the same rule.
(check-refused "a/b" "sha256" digest '(("goonixAddressing" . "content")))
(close-connection store)
(display "output names checked: PASS\n")
