;; The daemon's rewrite of a content-addressed output creates a new file, or a
;; new link, beside the one it rewrites.  A build whose output has something
;; under that name already fails, as with the C++ daemon (ca.cc), and nothing
;; is created outside the output.  Real builds; the builder is the test seed's
;; static bash, with programs of the machine.
(use-modules (guix store) (guix derivations) (srfi srfi-34))

(setvbuf (current-output-port) 'line)

(define fixture (getenv "GOONIX_CA_TEMPORARY_FIXTURE"))
(define bin (getenv "GOONIX_CA_TEMPORARY_BIN"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define cached-bash
  (string-append (getenv "HOME") "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash"))
(define shell (add-to-store store "bash" #t "sha256" cached-bash))

;; A name in the test's own directory under which there is nothing, before and
;; after.
(define unused (string-append fixture "/made-by-nobody"))

(define (program name . arguments)
  (string-append (string-join (cons (string-append bin "/" name) arguments))
                 "\n"))

(define output-with-a-file
  (string-append (program "mkdir" "$out") "printf probe > $out/file\n"))

(define failures 0)

;; Build a content-addressed output by the shell script TEXT: it succeeds if
;; EXPECTED is `built', or fails with EXPECTED said.
(define (check what name text expected)
  (let* ((script (add-text-to-store store (string-append name ".sh") text))
         (drv (derivation store name shell (list "-e" script)
                          #:sources (list shell script)
                          #:addressing 'content))
         (failure #f)
         (output
          (call-with-output-string
            (lambda (port)
              (parameterize ((current-build-output-port port))
                (guard (c ((store-protocol-error? c)
                           (set! failure (store-protocol-error-message c))))
                  (build-derivations store (list drv)))))))
         (outside (false-if-exception (lstat unused)))
         (ok? (and (not outside)
                   (if (eq? expected 'built)
                       (not failure)
                       (and failure
                            (or (string-contains output expected)
                                (string-contains failure expected))
                            #t)))))
    (unless ok?
      (set! failures (+ failures 1))
      (display output))
    (format #t "~a ~a: ~a~a~%" (if ok? "PASS" "FAIL") what
            (or failure "built")
            (if outside "; a file was created outside the output" ""))
    (when outside (delete-file unused))))

(check "an output with a file" "plain" output-with-a-file 'built)
(check "a file under the temporary's name" "taken-by-a-file"
       (string-append output-with-a-file
                      "printf other > $out/file.goonix-rewrite\n")
       "CA temporary file")
(check "a link under the temporary's name" "taken-by-a-link"
       (string-append output-with-a-file
                      (program "ln" "-s" unused "$out/file.goonix-rewrite"))
       "CA temporary file")
(check "a link under the temporary link's name" "taken-link"
       (string-append output-with-a-file
                      (program "ln" "-s" "$out/file" "$out/alias")
                      (program "ln" "-s" unused "$out/alias.goonix-new-link"))
       "CA temporary symlink")

(close-connection store)
(unless (zero? failures)
  (error "failed cases" failures))
(format #t "rewrite temporaries: PASS~%")
