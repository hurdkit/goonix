;; Regression: the local build platform contract (C++ daemon behaviour).
;; A derivation for another operating system than the daemon's own must not
;; be built locally: the exec phase reports the C++ platform error and the
;; build fails with status 100 (permanent; a fixed-output one with 1), the
;; output never becomes valid.  A derivation for the daemon's own system
;; builds (successful control).  PLATFORM_MISMATCH_SCENARIO selects:
;;   local        - native control, mismatch rejection, i686-linux alias not
;;                  rejected as a platform, fixed-output reject, local-build?
;;                  mismatch reject; no offload.
;;   offload      - a mismatched derivation that does not prefer a local build
;;                  is offered to the offload hook first; a declining hook
;;                  leads to the local build, rejected with the platform
;;                  message (C++ tryBuildHook before startBuilder).
;;   substitute   - a mismatched derivation with a valid substitute is
;;                  substituted, not rejected (C++ haveDerivation asks the
;;                  substituter for the outputs before tryToBuild).
(use-modules (guix store) (guix derivations) (guix tests) (guix utils)
             (rnrs bytevectors) (ice-9 optargs) (ice-9 textual-ports)
             (srfi srfi-1) (srfi srfi-11) (srfi srfi-34))

(define (assert condition message) (unless condition (error message)))

(define scenario (getenv "PLATFORM_MISMATCH_SCENARIO"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(define (local-trace! port)
  (set-build-options port #:use-substitutes? #f #:offload? #f))

;; The builder shell: the test seed's static bash, as fixed-output-mismatch.
(define shell
  (add-to-store store "bash" #t "sha256"
                (string-append (getenv "HOME")
                               "/.cache/goonix-test-seed/6f887d45fa0f7e59-bash")))
(define (script name text) (add-text-to-store store (string-append name ".sh") text))

;; Build DRV capturing its build output; result is (built) or
;; (failed MESSAGE STATUS) and the captured output is the second value.
(define (attempt drv)
  (let ((port (open-output-string)))
    (let ((result
           (parameterize ((current-build-output-port port))
             (guard (c ((store-protocol-error? c)
                        (list 'failed (store-protocol-error-message c)
                              (store-protocol-error-status c))))
               (build-derivations store (list drv))
               (list 'built)))))
      (values result (get-output-string port)))))

(define* (build-derivation name system #:key (local? #f) (hash #f))
  (let* ((body (script name (string-append "printf " name " > $out\n")))
         (drv (if hash
                  (derivation store name shell (list "-e" body)
                              #:sources (list shell body) #:system system
                              #:local-build? local?
                              #:hash hash #:hash-algo 'sha256 #:recursive? #f)
                  (derivation store name shell (list "-e" body)
                              #:sources (list shell body) #:system system
                              #:local-build? local?))))
    drv))

(define (other-kernel-system)
  ;; A system type of another operating system kernel than this daemon's.
  "aarch64-freebsd")

(define (other-kernel-systems)
  ;; Both spellings of a foreign system: the one the gate used on GNU/Hurd
  ;; (x86_64-pc-gnu, a GNU triplet rather than a Guix system type) and the
  ;; plain one.  Whichever is not this daemon's own is rejected alike; the
  ;; sameOperatingSystemKernel comparison sees "-gnu" or "-pc-gnu" against
  ;; its own kernel part.
  (let ((own (%current-system)))
    (filter (lambda (s) (not (string=? s own)))
            '("x86_64-pc-gnu" "x86_64-gnu" "x86_64-linux"))))

(define (own-system) (%current-system))

(define (expect-rejected name drv expected-status)
  (let-values (((result output) (attempt drv)))
    (format #t "~a: result=~s~%" name result)
    (assert (eq? 'failed (car result))
            (string-append name ": the build was accepted"))
    (assert (= expected-status (caddr result))
            (string-append name ": wrong status "
                           (number->string (caddr result))))
    (assert (not (valid-path? store (derivation->output-path drv)))
            (string-append name ": the rejected output became valid"))
    (let ((drv-path (derivation-file-name drv)))
      (assert (string-contains output
                 (string-append "while setting up the child process: in phase exec: a `"
                                (derivation-system drv)
                                "' is required to build `" drv-path
                                "', but I am a `" (own-system) "'"))
              (string-append name ": no platform message in the build output"))
      (assert (string-contains output
                 (string-append "@ unsupported-platform " drv-path " "
                                (derivation-system drv)))
              (string-append name ": no unsupported-platform trace"))
      (assert (string-contains output
                 (string-append "@ build-failed " drv-path
                                " - 1 builder for `" drv-path
                                "' failed with exit code 1"))
              (string-append name ": no build-failed trace")))
    (format #t "~a: rejected with the platform message: PASS~%" name)))

(define (expect-built name drv)
  (let-values (((result output) (attempt drv)))
    (format #t "~a: result=~s~%" name result)
    (assert (eq? 'built (car result))
            (string-append name ": the build failed: " output))
    (assert (valid-path? store (derivation->output-path drv))
            (string-append name ": the built output is not valid")))
  (format #t "~a: built: PASS~%" name))

;; Substitution stays on for the substitute scenario: wopSetOptions only
;; clears build-use-substitutes for a connection when the daemon has it on,
;; so a #f here could not be turned back on later on the same connection
;; (C++ nix-daemon.cc readInt/ignore and the Haskell daemon alike).
(let ((local? (not (string=? "substitute" scenario))))
  (set-build-options store #:use-substitutes? (not local?) #:offload? #f
                     #:substitute-urls (%test-substitute-urls)))
(%graft? #f)

(case (string->symbol scenario)
  ((local)
   ;; Successful control: the daemon's own system builds.
   (expect-built "native-control" (build-derivation "native-control" (own-system)))
   ;; The mismatch is rejected with the C++ platform error.
   (expect-rejected "platform-mismatch"
                    (build-derivation "platform-mismatch" (other-kernel-system))
                    100)
   ;; A further foreign spelling is rejected alike: the GNU triplet
   ;; x86_64-pc-gnu (the value the iter-22 gate used; on GNU/Hurd the
   ;; daemon's own system is x86_64-gnu) is another kernel part than either
   ;; own, so the refusal does not depend on how the foreign system is spelled.
   (for-each
    (lambda (foreign)
      (unless (string=? foreign (other-kernel-system))
        (expect-rejected (string-append "platform-mismatch-" foreign)
                         (build-derivation (string-append "platform-mismatch-"
                                                          foreign)
                                           foreign)
                         100)))
    (other-kernel-systems))
   ;; A fixed-output derivation of another operating system is rejected too;
   ;; C++ treats its failure as transient (status 1).
   (expect-rejected "platform-mismatch-fixed-output"
                    (build-derivation "platform-mismatch-fixed-output"
                                      (other-kernel-system)
                                      #:hash (make-bytevector 32 0))
                    1)
   ;; preferLocalBuild does not bypass the platform contract.
   (expect-rejected "platform-mismatch-local-build"
                    (build-derivation "platform-mismatch-local-build"
                                      (other-kernel-system) #:local? #t)
                    100)
   ;; The Linux 32-bit alias (i686-linux on x86_64-linux) is not rejected as
   ;; a platform mismatch; on other systems the contract still refuses it.
   (let ((drv (build-derivation "i686-alias" "i686-linux")))
     (if (string=? (own-system) "x86_64-linux")
         (let-values (((result output) (attempt drv)))
           (format #t "i686-alias: result=~s~%" result)
           (assert (not (string-contains output "is required to build"))
                   "i686-linux was rejected as a platform mismatch")
           (format #t "i686 alias is not a platform mismatch: PASS~%"))
         (expect-rejected "i686-alias" drv 100))))
  ((offload)
   ;; Offload precedence: a mismatched derivation that does not prefer a local
   ;; build is still offered to the offload hook first (C++ tryBuildHook runs
   ;; before startBuilder, where the platform is checked).  The hook declines,
   ;; so the local build is attempted and rejected with the platform message.
   (set-build-options store #:use-substitutes? #f #:offload? #t)
   (let ((drv (build-derivation "platform-mismatch-offload"
                                (other-kernel-system))))
     (let-values (((result output) (attempt drv)))
       (format #t "offload mismatch: result=~s~%" result)
       (assert (eq? 'failed (car result))
               "the mismatched derivation was accepted")
       (assert (= 100 (caddr result)) "wrong status")
       (assert (string-contains output "is required to build")
               "no platform message in the build output")))
   ;; The hook was offered the mismatched derivation before the local build.
   (let* ((log (getenv "PLATFORM_MISMATCH_HOOK_LOG"))
          (text (call-with-input-file log get-string-all)))
     (format #t "hook log:\n~a" text)
     (assert (string-contains text (string-append "request 1 "
                                                  (other-kernel-system) " "))
             "the mismatch was never offered to the offload hook"))
   (format #t "offload is offered a mismatched derivation before the local build: PASS~%"))
 ((substitute)
  ;; A valid substitute for a mismatched derivation is used: C++ haveDerivation
  ;; asks the substituter for the invalid outputs before tryToBuild, where the
  ;; platform is looked at.
  (set-build-options store #:use-substitutes? #t #:offload? #f
                     #:substitute-urls (%test-substitute-urls))
  (let ((drv (build-derivation "platform-mismatch-substituted"
                               (other-kernel-system))))
    (with-derivation-substitute drv "substituted platform mismatch\n"
      (let-values (((result output) (attempt drv)))
        (format #t "substituted mismatch: result=~s~%" result)
        (assert (eq? 'built (car result))
                (string-append "the substitute was not used: " output))
        (assert (valid-path? store (derivation->output-path drv))
                "the substituted output is not valid")
        (assert (string=? "substituted platform mismatch\n"
                          (call-with-input-file (derivation->output-path drv)
                            get-string-all))
                "wrong substituted contents")))
    (format #t "mismatched derivation with a valid substitute: PASS~%")))
 (else (error "unknown PLATFORM_MISMATCH_SCENARIO" scenario)))

(close-connection store)
(format #t "platform mismatch scenario ~a: PASS~%" scenario)
