;; Regression: the build chroot gives a builder what the C++ daemon gives it
;; (see sandbox-environment.sh).
;;
;; Usage: sandbox-environment.scm RECORD [SEED]
;; Builds, with the daemon of GUIX_DAEMON_SOCKET or the default one, a
;; derivation whose builder, sandbox-environment-builder.scm run by the
;; bootstrap Guile, writes down the environment it sees in its chroot.  The
;; record is written as it is to RECORD.raw and normalised to RECORD, which
;; the drivers compare with the record of the C++ daemon.  Prints the result
;; of each check of /dev and exits with status 1 when one fails.  SEED is a
;; directory of saved downloads (its index.tsv as seed-restore.scm reads it):
;; the bootstrap executables and the bootstrap Guile's tarball are added from
;; there when it has them, so that the build downloads nothing.
;;
;; One check is not the builder's: a directory given to the daemon as
;; INSIDE=OUTSIDE in build-extra-chroot-dirs (guix-daemon --chroot-directory)
;; is OUTSIDE of the host mounted at INSIDE in the chroot (C++ startBuilder);
;; a second derivation reads a file there, on a connection of its own.
(use-modules (guix store) (guix derivations) (guix packages) (guix utils)
             (gnu packages bootstrap)
             (ice-9 match) (ice-9 rdelim) (ice-9 regex) (ice-9 textual-ports)
             (srfi srfi-1) (srfi srfi-34))

(define-values (record seed)
  (match (command-line)
    ((_ record) (values record #f))
    ((_ record seed) (values record seed))))

(define here (dirname (car (command-line))))

(define (restore-seed store seed)
  ;; Only what the bootstrap Guile is made of.
  (define names
    (list "bash" "mkdir" "tar" "xz"
          (basename (bootstrap-guile-url-path (%current-system)))))
  (let ((index (string-append seed "/index.tsv")))
    (when (file-exists? index)
      (call-with-input-file index
        (lambda (port)
          (let loop ()
            (let ((line (read-line port)))
              (unless (eof-object? line)
                (match (string-split line #\tab)
                  ((name recursive "sha256" _ file)
                   (when (member name names)
                     (add-to-store store name (string=? recursive "1") "sha256"
                                   (string-append seed "/" file))))
                  (_ #f))
                (loop)))))))))

(define (connect)
  (match (getenv "GUIX_DAEMON_SOCKET")
    (#f (open-connection))
    (socket (open-connection socket))))

(define store (connect))

(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)
(when seed (restore-seed store seed))

(define guile-drv (package-derivation store %bootstrap-guile))
(define builder
  (add-text-to-store store "sandbox-environment-builder.scm"
                     (call-with-input-file
                         (string-append here "/sandbox-environment-builder.scm")
                       get-string-all)
                     '()))
(define drv
  (derivation store "sandbox-environment"
              (string-append (derivation->output-path guile-drv) "/bin/guile")
              (list "--no-auto-compile" builder)
              #:inputs (list (derivation-input guile-drv '("out")))
              #:sources (list builder)))
(define out (derivation->output-path drv))

;; A record that another run left in this store tells nothing of this daemon.
(when (valid-path? store out)
  (format #t "sandbox-environment: ~a is valid already; run in a fresh store~%" out)
  (exit 2))

(guard (c ((store-protocol-error? c)
           (format #t "sandbox-environment: build failed: ~a~%"
                   (store-protocol-error-message c))
           (exit 1)))
  (build-derivations store (list drv)))

(define (chroot-directory-check)
  ;; "check chroot-dir ok", or why not.
  (define outside (string-append (dirname record) "/sandbox-environment-extra"))
  (define raw-set-options
    (hashq-ref (module-ref (resolve-module '(guix store)) '%client-stubs)
               'set-options))
  (define other (connect))
  (unless (file-exists? outside) (mkdir outside))
  (call-with-output-file (string-append outside "/marker")
    (lambda (port) (display "through build-extra-chroot-dirs\n" port)))
  (raw-set-options other #:keep-failed? #f #:keep-going? #f #:fallback? #f
                   #:verbosity 0 #:offload? #f #:build-verbosity 0 #:log-type 0
                   #:print-build-trace #t #:use-substitutes? #f
                   #:settings `(("build-extra-chroot-dirs"
                                 . ,(string-append "/sandbox-environment-extra="
                                                   outside))))
  (let* ((drv (derivation other "sandbox-environment-chroot-dir"
                          (string-append (derivation->output-path guile-drv)
                                         "/bin/guile")
                          (list "--no-auto-compile" "-c" "\
(use-modules (ice-9 rdelim))
(let ((line (call-with-input-file \"/sandbox-environment-extra/marker\" read-line)))
  (call-with-output-file (getenv \"out\")
    (lambda (port) (display line port))))")
                          #:inputs (list (derivation-input guile-drv '("out")))))
         (result (guard (c ((store-protocol-error? c)
                            (string-append "FAIL "
                                           (store-protocol-error-message c))))
                   (build-derivations other (list drv))
                   (let ((text (call-with-input-file (derivation->output-path drv)
                                 get-string-all)))
                     (if (string=? text "through build-extra-chroot-dirs")
                         "ok"
                         (string-append "FAIL read " (object->string text)))))))
    (close-connection other)
    (string-append "check chroot-dir " result)))

(define raw
  (append (filter (lambda (line) (not (string-null? line)))
                  (string-split (call-with-input-file out get-string-all) #\newline))
          (list (chroot-directory-check))))

(define (value-of key)
  (any (lambda (line)
         (and (string-prefix? (string-append key " ") line)
              (substring line (+ 1 (string-length key)))))
       raw))

;; The builder runs as the first free user of the build users' pool, which
;; depends on what the daemon built before: its uid and gid are named, not
;; numbered.  Every user of the pool has the pool's group.
(define builder-uid (value-of "proc uid"))
(define builder-gid (value-of "proc gid"))

(define (name-id n)
  (cond ((equal? n builder-uid) "BUILDER-UID")
        ((equal? n builder-gid) "BUILDER-GID")
        (else n)))

(define (name-ids text)
  (regexp-substitute/global #f "[0-9]+" text
                            'pre (lambda (m) (name-id (match:substring m))) 'post))

(define (name-owner text)
  (regexp-substitute/global #f "(uid|gid)=([0-9]+)" text
                            'pre
                            (lambda (m)
                              (let ((field (match:substring m 1))
                                    (n (match:substring m 2)))
                                (string-append
                                 field "="
                                 (cond ((and (string=? field "uid")
                                             (equal? n builder-uid))
                                        "BUILDER-UID")
                                       ((and (string=? field "gid")
                                             (equal? n builder-gid))
                                        "BUILDER-GID")
                                       (else n)))))
                            'post))

(define (normalise-mountinfo line)
  ;; Kept: the mount point, its options and propagation, the file system's
  ;; type, source and options.  Dropped: the mount's and its parent's IDs and
  ;; the device number, which the kernel allocates, and the root of the
  ;; mount in its file system: for a bind mount that is the path of its
  ;; source on the host, which names the fixture's directories, and the
  ;; chroot itself is a directory of each daemon's own choosing (the C++
  ;; daemon makes it beside the derivation in the store, the Haskell daemon
  ;; in its state directory), which the builder cannot reach.  The numbers
  ;; of peer groups are the kernel's too.
  (let* ((fields (string-split line #\space))
         (tail (member "-" fields))
         (head (and tail (take fields (- (length fields) (length tail))))))
    (match (list head (and tail (cdr tail)))
      (((_ _ _ _ point options optional ...) (type source super . _))
       (string-join
        (list "mount" point
              (string-append "options=" options)
              (string-append "optional="
                             (string-join
                              (map (lambda (field)
                                     (regexp-substitute/global #f "[0-9]+" field
                                                               'pre "N" 'post))
                                   optional)
                              ","))
              (string-append "type=" type)
              (string-append "source=" source)
              (string-append "super=" super))
        " "))
      (_ (string-append "mount unparsed " line)))))

(define (normalise line)
  (cond
   ((string-prefix? "mountinfo " line)
    (normalise-mountinfo (substring line (string-length "mountinfo "))))
   ((string-prefix? "entry " line)
    (name-owner line))
   ((any (lambda (prefix) (string-prefix? prefix line))
         '("proc uid " "proc euid " "proc gid " "proc egid " "proc groups "
           "status Uid " "status Gid " "status Groups "
           "file /etc/passwd " "file /etc/group "))
    (name-ids line))
   ;; NStgid, NSpid, NSpgid, NSsid: the IDs of the process in each PID
   ;; namespace from the host's down; the outer ones are the host's and the
   ;; test's, so only how many there are and the innermost one are kept.
   ((string-match "^status (NS[a-z]+) (.*)$" line)
    => (lambda (m)
         (let ((ids (string-tokenize (match:substring m 2))))
           (format #f "status ~a levels=~a inner=~a"
                   (match:substring m 1) (length ids) (last ids)))))
   ;; Pipes and sockets are named by inode numbers.
   ((string-prefix? "fd " line)
    (regexp-substitute/global #f "(pipe|socket):\\[[0-9]+\\]" line
                              'pre 1 ":" 'post))
   (else line)))

(define (write-lines file lines)
  (call-with-output-file file
    (lambda (port)
      (for-each (lambda (line) (display line port) (newline port)) lines))))

(write-lines (string-append record ".raw") raw)
(write-lines record (map normalise raw))

(define checks
  (filter-map (lambda (line)
                (match (string-split line #\space)
                  (("check" name "ok") (cons name #t))
                  (("check" name "FAIL" reason ...)
                   (cons name (string-join reason " ")))
                  (_ #f)))
              raw))

(for-each (match-lambda
            ((name . #t) (format #t "~a: pass~%" name))
            ((name . reason) (format #t "~a: FAIL ~a~%" name reason)))
          checks)
(exit (and (pair? checks) (every (match-lambda ((_ . result) (eq? result #t)))
                                 checks)))
