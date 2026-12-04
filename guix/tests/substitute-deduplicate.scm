;;; goonix: a real daemon-option/substituter regression, kept out of the
;;; upstream test file's hook.  The caller supplies the signature procedure so
;;; this fixture uses the same keys and narinfo format as tests/substitute.scm.
(define-module (guix tests substitute-deduplicate)
  #:use-module (guix config)
  #:use-module ((guix store) #:select (%store-prefix))
  #:use-module ((guix base32) #:select (bytevector->nix-base32-string))
  #:use-module (gcrypt hash)
  #:use-module ((guix utils) #:select (call-with-temporary-directory))
  #:use-module ((guix build utils) #:select (delete-file-recursively))
  #:use-module (guix serialization)
  #:use-module (rnrs bytevectors)
  #:use-module (rnrs io ports)
  #:use-module (ice-9 binary-ports)
  #:use-module (srfi srfi-26)
  #:export (check-no-deduplication))

(define (shell-quote string)
  ;; Quote one argument for the POSIX shell, including temporary paths
  ;; containing whitespace or other shell metacharacters.
  (string-append "'"
                 (string-join (string-split string #\') "'\\''")
                 "'"))

(define (plain-file-nar-sha256 string)
  (sha256 (call-with-output-bytevector
           (lambda (port)
             (let ((bv (string->utf8 string)))
               (call-with-input-bytevector
                bv
                (lambda (contents)
                  (write-file-tree #t port
                                   #:file-type+size
                                   (lambda (_)
                                     (values 'regular
                                             (bytevector-length bv)))
                                   #:file-port
                                   (const contents)))))))))

(define (check-no-deduplication signature-field)
  "Restore a minimum-sized file with deduplicate=no and report its effects."
  (let* ((store (%store-prefix))
         (item (string-append store
                              "/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo"))
         ;; At %DEDUPLICATION-MINIMUM-SIZE, not below it: small files never
         ;; acquire a .links entry even when deduplication is enabled.
         (contents (make-string 8192 #\d))
         (nar-hash (plain-file-nar-sha256 contents))
         (link (string-append store "/.links/"
                              (bytevector->nix-base32-string nar-hash)))
         (destination (string-append store
                                     "/substitute-no-deduplication")))
    (call-with-temporary-directory
     (lambda (directory)
       (let* ((source (string-append directory "/example.out"))
              (nar (string-append directory "/example.nar"))
              (url (string-append "file://" directory)))
         (call-with-output-file source
           (cut display contents <>))
         (call-with-output-file nar
           (cut write-file source <>))
         (let* ((narinfo
                 (format #f "StorePath: ~a
URL: example.nar
Compression: none
NarHash: sha256:~a
NarSize: ~a
References:
Deriver: cccccccccccccccccccccccccccccccc-foo.drv
System: mips64el-linux
"
                         item (bytevector->nix-base32-string nar-hash)
                         (stat:size (stat nar))))
                (signed (string-append narinfo "Signature: "
                                       (signature-field narinfo) "\n"))
                (old-options (getenv "_NIX_OPTIONS")))
           (dynamic-wind
             (lambda ()
               (false-if-exception (delete-file-recursively destination))
               (false-if-exception (delete-file link))
               (call-with-output-file (string-append directory
                                                     "/nix-cache-info")
                 (lambda (port)
                   (format port "StoreDir: ~a\nWantMassQuery: 0\n" store)))
               (call-with-output-file
                   (string-append directory
                                  "/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo")
                 (cut display signed <>))
               (call-with-output-file (string-append directory "/command")
                 (lambda (port)
                   (format port "substitute ~a ~a\n" item destination)))
               ;; The daemon's option parser is a top-level delay, forced by
               ;; module initialization.  It must be set in a new process, not
               ;; replaced as a private binding in this loaded test process.
               (setenv "_NIX_OPTIONS"
                       (string-append "substitute-urls=" url "\n"
                                      "deduplicate=no\n")))
             (lambda ()
               (let* ((reply-file (string-append directory "/reply"))
                      ;; A fresh substituter defaults to daemon reply fd 4;
                      ;; the test's #f parameter is only for in-process calls.
                      ;; The command file closes its stdin after one request.
                      ;; Quote fixture paths for POSIX sh. Scheme's ~s is
                      ;; not shell quoting and makes redirection operands
                      ;; invalid even for ordinary temporary paths.
                      (command
                       (format #f "guix substitute --substitute < ~a 4> ~a"
                               (shell-quote (string-append directory "/command"))
                               (shell-quote reply-file)))
                      (status (status:exit-val (system* "sh" "-c" command)))
                      (reply (if (file-exists? reply-file)
                                 (call-with-input-file reply-file get-string-all)
                                 "no daemon reply\n")))
                 ;; The link field shows the intended RED: old code treats
                 ;; "no" as true and makes this link.  The reply, contents and
                 ;; status distinguish that from a failed restoration.
                 (list (and (string-prefix? "success " reply)
                            (not (not (string-contains reply "\n"))))
                       (file-exists? link)
                       ;; Keep the logged value bounded and independent of
                       ;; the child's interleaved progress diagnostics.  The
                       ;; byte count still proves the complete restore.
                       (and (file-exists? destination)
                            (call-with-input-file destination
                              (lambda (port)
                                (let ((text (get-string-all port)))
                                  (and (= (string-length text)
                                          (string-length contents))
                                       (string=? text contents))))))
                       status)))
             (lambda ()
               (if old-options
                   (setenv "_NIX_OPTIONS" old-options)
                   (unsetenv "_NIX_OPTIONS"))
               (false-if-exception (delete-file-recursively destination))
               (false-if-exception (delete-file link))))))))))
