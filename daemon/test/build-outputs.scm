;; The client side of build-outputs.sh.
;;
;; Usage: build-outputs.scm CASE INPUTS USERS MODE
;;   Run CASE against the daemon of GUIX_DAEMON_SOCKET; INPUTS is the
;;   directory of the archives the builders unpack, USERS "pool" when the
;;   daemon has build users, MODE "sandbox" or "direct".  Prints "CASE: pass".
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             ((guix hash) #:select (file-hash*))
             ((gcrypt hash) #:select (sha256))
             (sqlite3)
             (gnu packages bootstrap)
             (ice-9 binary-ports)
             (rnrs bytevectors)
             ((guix build utils) #:select (delete-file-recursively))
             (ice-9 ftw) (ice-9 textual-ports)
             (srfi srfi-1) (srfi srfi-34))

(define case-name (cadr (command-line)))
(define inputs (caddr (command-line)))
(define build-users? (string=? (cadddr (command-line)) "pool"))
(define sandbox? (string=? (list-ref (command-line) 4) "sandbox"))
(define store (open-connection (getenv "GUIX_DAEMON_SOCKET")))
(set-build-options store #:use-substitutes? #f #:offload? #f)
(%graft? #f)

(define (bootstrap name)
  (add-to-store store name #t "sha256"
                (search-bootstrap-binary name (%current-system))))
(define shell (bootstrap "bash"))
(define mkdir (bootstrap "mkdir"))
(define tar (bootstrap "tar"))

(define* (make script #:key (outputs '("out")) input)
  (let ((builder (add-text-to-store
                  store (string-append "outputs-" case-name ".sh") script))
        (input (and input
                    (add-to-store store input #f "sha256"
                                  (string-append inputs "/" input)))))
    (derivation store (string-append "outputs-" case-name)
                shell (list "-e" builder)
                #:outputs outputs
                #:sources (cons* shell mkdir tar builder
                                 (if input (list input) '()))
                #:env-vars `(("mkdir" . ,mkdir) ("tar" . ,tar)
                             ,@(if input `(("input" . ,input)) '())))))

(define builds
  (string-append (getenv "GUIX_STATE_DIRECTORY") "/build"))
(define (entries prefix)
  (map (lambda (name) (string-append builds "/" name))
       (or (scandir builds (lambda (name) (string-prefix? prefix name)))
           '())))

(define (mode-of file) (stat:perms (lstat file)))
(define (owner-of file) (stat:uid (lstat file)))
(define (present? path)
  (->bool (false-if-exception (lstat path))))

;; A process that runs THUNK, as user ID when that is not #f; it exits with 0
;; when THUNK returns true.
(define (run-as id thunk)
  (let ((pid (primitive-fork)))
    (if (zero? pid)
        (primitive-exit
         (if (false-if-exception
              (begin
                (when id (setgroups #()) (setgid id) (setuid id))
                (thunk)))
             0 1))
        pid)))

(define (succeeded? pid)
  (eqv? 0 (status:exit-val (cdr (waitpid pid)))))

(define (wait-until done?)
  (let loop ((n 0))
    (cond ((done?) #t)
          ((= n 600) #f)
          (else (usleep 100000) (loop (+ n 1))))))

;; Build DRV, which fails, with --keep-failed.  True when it does and the
;; client is told where the build directory is kept.
(define (build-and-keep drv)
  (let ((connection (open-connection (getenv "GUIX_DAEMON_SOCKET")))
        (log (open-output-string)))
    (set-build-options connection #:use-substitutes? #f #:offload? #f
                       #:keep-failed? #t)
    (and (string? (parameterize ((current-build-output-port log))
                    (build drv connection)))
         (->bool (string-contains
                  (get-output-string log)
                  (string-append "note: keeping build directory `"
                                 (getenv "GUIX_STATE_DIRECTORY")
                                 "/build/goonix-build-"))))))

(define* (output drv #:optional (name "out"))
  (derivation->output-path drv name))

;; #t, or why the build of DRV failed.
(define* (build drv #:optional (connection store) (mode (build-mode normal)))
  (guard (c ((store-protocol-error? c) (store-protocol-error-message c)))
    (build-derivations connection (list drv) mode)
    #t))

(define (contents file)
  (call-with-input-file file get-string-all))

;; A process of its own that builds DRV; it exits with 0 when that succeeds.
(define* (client drv #:optional (mode (build-mode normal)))
  (run-as #f (lambda ()
               (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
                 (set-build-options store #:use-substitutes? #f #:offload? #f)
                 (eq? #t (build drv store mode))))))

;; A process of its own that builds DRV and writes what it is told to the file
;; SAID; it exits with 0 when the build succeeds.
(define (client-saying drv said)
  (run-as #f (lambda ()
               (let ((store (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
                 (set-build-options store #:use-substitutes? #f #:offload? #f)
                 (let ((result (call-with-output-file said
                                 (lambda (port)
                                   (parameterize ((current-build-output-port port))
                                     (build drv store))))))
                   (eq? #t result))))))

;; Open for writing what the processes running the builder script NAME have as
;; their standard output, where that is a pipe.  Return (PID . PORT) pairs.
(define (take-logs name)
  (filter-map
   (lambda (pid)
     (let* ((directory (string-append "/proc/" pid))
            (line (false-if-exception
                   (contents (string-append directory "/cmdline"))))
            (file (string-append directory "/fd/1")))
       (and line
            (string-contains line name)
            (let ((link (false-if-exception (readlink file))))
              (and link (string-prefix? "pipe:" link)))
            (let ((port (false-if-exception (open file O_WRONLY))))
              (and port
                   (begin (setvbuf port 'none) (cons pid port)))))))
   (or (scandir "/proc" string->number) '())))

;; #t or #f as the process PID exits with 0 or not within SECONDS, or #f when
;; it has not ended by then.  Meanwhile write to the PORTS, when given.
(define (ends-within pid seconds ports)
  (let loop ((n (* seconds 20)))
    (let ((done (waitpid pid WNOHANG)))
      (cond ((not (zero? (car done)))
             (if (eqv? 0 (status:exit-val (cdr done))) #t 'failed))
            ((zero? n) #f)
            (else
             (for-each (lambda (port)
                         (false-if-exception (display "." port)))
                       (or ports '()))
             (usleep 50000)
             (loop (- n 1)))))))

(define (store-items)
  (scandir (%store-prefix)
           (lambda (name)
             (not (or (member name '("." ".." ".links" "trash"))
                      (string-suffix? ".lock" name))))))

;; A file of a finished output is read-only, the daemon's and dated 1.
(define (canonical? file mode)
  (let ((st (lstat file)))
    (and (= (stat:perms st) mode)
         (= (stat:uid st) (getuid))
         (= (stat:mtime st) 1))))

;; In the direct mode, a builder waits for the file GO.
(define go (string-append inputs "/go-" case-name))
(false-if-exception (delete-file go))
(define (let-go)
  (call-with-output-file go (const #t))
  (chmod go #o644))

;; A pause; in the sandbox, which does not show the fifo, none.
(define (wait-on-tick)
  (string-append "[ ! -p " inputs "/tick ] || read -t 0.05 _ <> " inputs
                 "/tick || true"))

;; Writes a part of its output, then, in the direct mode, waits to be let go.
(define (waiting-script)
  (string-append "\"$mkdir\" \"$out\"
if [ ! -e " go " ]; then
  echo partial > \"$out/partial\"
  while [ ! -e " go " ]; do " (wait-on-tick) "; done
fi
echo full > \"$out/full\"\n"))

(define failures '())
(define (expect what ok)
  (unless ok
    (set! failures (cons what failures))
    (format #t "  not so: ~a~%" what)))

;; A shell command that makes, below the current directory, names too long to
;; be used whole.
(define deep "n=$(printf 'a%.0s' {1..200}); i=0
while [ $i -lt 30 ]; do \"$mkdir\" $n; cd -P $n; i=$((i+1)); done
echo deep > file\n")

(cond
 ;; A builder leaves in its build directory, and in its /tmp where that is its
 ;; own, a tree that is not easy to delete: the build succeeds, the tree goes,
 ;; and what a link in it pointed at stays.
 ((string=? case-name "deep")
  (let* ((drv (make (string-append
                     "\"$mkdir\" \"$out\"; cd \"$NIX_BUILD_TOP\"
\"$tar\" xpf \"$input\"\n"
                     (if sandbox? (string-append "( cd /tmp\n" deep ")\n") "")
                     deep)
                    #:input "tree.tar")))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "the output is valid" (valid-path? store (output drv)))
    (expect "what a link pointed at is there"
            (equal? (contents (string-append inputs "/sentinel/file"))
                    "keep"))))
 ;; Who can reach what a build has while it runs, and what --keep-failed
 ;; leaves: for a client that is another user, and, with build users, for root.
 ((string=? case-name "directory")
  (let* ((script "cd \"$NIX_BUILD_TOP\"; \"$tar\" xpf \"$input\"
s=$SECONDS; while [ $((SECONDS - s)) -lt 8 ]; do :; done
exit 1\n")
         (kept-by
          (lambda (client script)
            (let* ((drv (make script #:input "bits.tar"))
                   (before (entries "goonix-build-"))
                   (new (lambda ()
                          (lset-difference string=? (entries "goonix-build-")
                                           before)))
                   (pid (run-as client (lambda () (build-and-keep drv)))))
              (expect "one build directory"
                      (wait-until (lambda () (= 1 (length (new))))))
              (let* ((outer (car (new)))
                     (top (string-append outer "/top")))
                (expect "the builder's directory is below another"
                        (wait-until
                         (lambda () (present? (string-append top "/w")))))
                (expect "the outer one is closed"
                        (= (mode-of outer)
                           (if (and build-users? (not sandbox?)) #o750 #o700)))
                (expect "and the daemon's" (= (owner-of outer) (getuid)))
                (expect "the builder's own is its alone"
                        (= (mode-of top) #o700))
                (expect "the builder owns it"
                        (if build-users?
                            (<= 1 (owner-of top) 3)
                            (= (owner-of top) (getuid))))
                (when build-users?
                  (expect "another user cannot look in"
                          (not (succeeded?
                                (run-as 41 (lambda () (opendir top)))))))
                ;; The builder runs: the sandbox helper has done all that it
                ;; does to the root.
                (when sandbox?
                  (let ((sandbox (entries "goonix-sandbox-")))
                    (expect "a sandbox and its plan" (= 2 (length sandbox)))
                    (for-each
                     (lambda (entry)
                       (expect (string-append (basename entry)
                                              " is closed to others")
                               (zero? (logand (mode-of entry) #o077)))
                       (when (and build-users?
                                  (eq? 'directory (stat:type (lstat entry))))
                         (expect "another user cannot reach the root"
                                 (not (succeeded?
                                       (run-as 41 (lambda ()
                                                    (lstat (string-append
                                                            entry "/top")))))))))
                     sandbox)))
                (expect "the build fails and says where it is kept"
                        (succeeded? pid))
                (values outer top))))))
    (call-with-values
        (lambda () (kept-by (and build-users? 40) script))
      (lambda (outer top)
        (let ((kept (if sandbox? outer top))
              (client (if build-users? 40 (getuid))))
          (expect "it is kept" (present? (string-append kept "/w")))
          (expect "readable" (= (mode-of kept) #o755))
          (expect "the client's"
                  (and (= (owner-of kept) client)
                       (= (owner-of (string-append kept "/w")) client)))
          (expect "no special bit"
                  (= (mode-of (string-append kept "/s")) #o755))
          (expect "not written by others"
                  (= (mode-of (string-append kept "/w")) #o664)))))
    (when build-users?
      (call-with-values
          (lambda () (kept-by #f (string-append "# root\n" script)))
        (lambda (outer top)
          (expect "root's is kept" (present? (string-append top "/w")))
          (expect "readable for root" (= (mode-of top) #o755))
          (expect "no special bit, root"
                  (= (mode-of (string-append top "/s")) #o755))
          (expect "closed to others in the sandbox"
                  (= (mode-of outer) (if sandbox? #o700 #o755))))))
    (for-each delete-file-recursively (entries "goonix-build-"))))
 ;; A path that is imported while it is built: the import waits for the
 ;; build.
 ((string=? case-name "import")
  (let* ((name (string-append "outputs-" case-name))
         (directory (string-append inputs "/fixed"))
         (archive (string-append inputs "/" case-name ".nar"))
         (builder (add-text-to-store
                   store (string-append name ".sh")
                   (string-append "\"$mkdir\" \"$out\"; echo partial > \"$out/full\"
while [ ! -e " go " ]; do " (wait-on-tick) "; done
echo full > \"$out/full\"\n")))
         (drv (derivation store name shell (list "-e" builder)
                          #:hash (file-hash* directory #:recursive? #t)
                          #:hash-algo 'sha256 #:recursive? #t
                          #:sources (list shell mkdir builder)
                          #:env-vars `(("mkdir" . ,mkdir))))
         (out (output drv)))
    ;; The same item from a source, exported by a process of its own, whose
    ;; temporary root ends with it.
    (expect "the item is exported"
            (succeeded?
             (run-as #f (lambda ()
                          (let* ((store (open-connection
                                         (getenv "GUIX_DAEMON_SOCKET")))
                                 (source (add-to-store store name #t "sha256"
                                                       directory)))
                            (call-with-output-file archive
                              (lambda (port)
                                (export-paths store (list source) port
                                              #:sign? #f))
                              #:binary #t)
                            (string=? source out))))))
    (delete-paths store (list out))
    (let ((building (client drv)))
      (expect "the builder runs"
              (wait-until
               (lambda ()
                 (equal? (false-if-exception
                          (contents (string-append out "/full")))
                         "partial\n"))))
      (let ((importing
             (run-as #f (lambda ()
                          (let ((store (open-connection
                                        (getenv "GUIX_DAEMON_SOCKET"))))
                            (call-with-input-file archive
                              (lambda (port) (import-paths store port))
                              #:binary #t)
                            #t)))))
        (sleep 3)
        (expect "the import waits for the build"
                (not (valid-path? store out)))
        (let-go)
        (expect "the build succeeds" (succeeded? building))
        (expect "the import succeeds" (succeeded? importing))
        (expect "the path holds what the build made"
                (and (valid-path? store out)
                     (equal? (contents (string-append out "/full"))
                             "full\n")))))))
 ;; A collection runs while a path is imported, after the path is made and
 ;; before it is registered: it is not taken.  The database is held so that the
 ;; import stays there while the collection runs.
 ((string=? case-name "collected")
  ;; The daemon must read through another connection's write transaction.
  (let* ((db (sqlite-open (string-append (getenv "GUIX_DATABASE_DIRECTORY")
                                         "/db.sqlite")))
         (stmt (sqlite-prepare db "PRAGMA journal_mode"))
         (mode (vector-ref (sqlite-step stmt) 0)))
    (sqlite-finalize stmt)
    (sqlite-close db)
    (unless (string-ci=? mode "wal")
      (format #t "collected: SKIP (requires WAL, journal_mode=~a)~%" mode)
      (exit 77)))
  (let* ((name (string-append "outputs-" case-name))
         (directory (string-append inputs "/fixed"))
         (archive (string-append inputs "/" case-name ".nar"))
         (named (string-append inputs "/" case-name ".path"))
         (ready (string-append inputs "/" case-name ".ready"))
         (socket (getenv "GUIX_DAEMON_SOCKET")))
    (for-each (lambda (file) (false-if-exception (delete-file file)))
              (list named ready))
    ;; The item from a source, exported by a process of its own, whose
    ;; temporary root ends with it.
    (expect "the item is exported"
            (succeeded?
             (run-as #f (lambda ()
                          (let* ((store (open-connection socket))
                                 (item (add-to-store store name #t "sha256"
                                                     directory)))
                            (call-with-output-file archive
                              (lambda (port)
                                (export-paths store (list item) port
                                              #:sign? #f))
                              #:binary #t)
                            (call-with-output-file named
                              (lambda (port) (display item port)))
                            #t)))))
    (let ((out (contents named))
          (collector (open-connection socket)))
      ;; Before the database is held: nothing dead that the collection to
      ;; come would have to take from it, and the connections open.  The
      ;; daemon may not have seen the other process leave at once.
      (expect "the item is gone"
              (wait-until (lambda ()
                            (collect-garbage store)
                            (not (present? out)))))
      (let ((importing
             (run-as #f (lambda ()
                          (let ((store (open-connection socket)))
                            (call-with-output-file ready (const #t))
                            (wait-until (lambda () (present? go)))
                            (call-with-input-file archive
                              (lambda (port) (import-paths store port))
                              #:binary #t)
                            #t))))
            (database (begin
                        (wait-until (lambda () (present? ready)))
                        (sqlite-open (string-append
                                      (getenv "GUIX_DATABASE_DIRECTORY")
                                      "/db.sqlite")))))
        (sqlite-exec database "BEGIN IMMEDIATE;")
        (let-go)
        (expect "the path is made"
                (wait-until (lambda ()
                              (eqv? 1 (false-if-exception
                                       (stat:mtime (lstat out)))))))
        (expect "and not registered yet" (not (valid-path? store out)))
        (collect-garbage collector)
        (expect "the collection leaves it" (present? out))
        (sqlite-exec database "COMMIT;")
        (sqlite-close database)
        (expect "the import succeeds" (succeeded? importing))
        (expect "the path is valid" (valid-path? store out))
        (expect "and there"
                (equal? (false-if-exception
                         (contents (string-append out "/full")))
                        "full\n"))))))
 ;; A builder ends and leaves a process that writes its output.  With build
 ;; users it is in a process group of its own, so that only its user finds it.
 ((string=? case-name "leftover")
  (let* ((drv (make (string-append
                     (if build-users? "set -m\n" "")
                     "echo first > \"$out\"
exec 3>>\"$out\"
( exec >/dev/null 2>&1 </dev/null
  i=0
  while [ $i -lt 5000 ]; do
    echo more >&3; i=$((i+1)); read -t 0.001 _ <> " inputs "/tick || true
  done ) &
exec 3>&-\n")))
         (out (output drv)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (sleep 8)
    (expect "the output is what was registered"
            (and (valid-path? store out)
                 (bytevector=? (path-info-hash (query-path-info store out))
                               (file-hash* out #:recursive? #t))))))
 ;; A builder ends and leaves a process that holds its log open: the build
 ;; does not wait for it.
 ((string=? case-name "holding")
  (let* ((drv (make (string-append
                     (if build-users? "set -m\n" "")
                     "echo done > \"$out\"
( s=$SECONDS
  while [ $((SECONDS - s)) -lt 60 ]; do " (wait-on-tick) "; done ) &\n")))
         (start (current-time)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "it does not wait for what is left"
            (< (- (current-time) start) 30))))
 ;; A builder ends and leaves a process outside its group that holds its log:
 ;; without build users and sandbox nothing finds it, and the build does not
 ;; wait for it for long.
 ((string=? case-name "apart")
  (let* ((drv (make (string-append "set -m
echo done > \"$out\"
( s=$SECONDS
  while [ $((SECONDS - s)) -lt 90 ]; do " (wait-on-tick) "; done ) &\n")))
         (start (current-time)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "it does not wait for what is left"
            (< (- (current-time) start) 60))
    (expect "the output is valid" (valid-path? store (output drv)))))
 ;; A process which is no part of the build, this one, holds the builder's
 ;; log: the build does not wait for it for long, and keeps the builder's
 ;; result.  The first stranger is silent, the second writes all the time.
 ((member case-name '("stranger" "chattering"))
  (let* ((chattering? (string=? case-name "chattering"))
         (drv (make (string-append "echo done > \"$out\"
s=$SECONDS
while [ ! -e " go " ] && [ $((SECONDS - s)) -lt 8 ]; do " (wait-on-tick) "; done\n")))
         (said (string-append inputs "/signals/said-" case-name))
         (building (client-saying drv said))
         (held '()))
    (sigaction SIGPIPE SIG_IGN)
    (expect "the stranger takes the log while the builder runs"
            (wait-until
             (lambda ()
               (set! held (take-logs (string-append "-outputs-" case-name ".sh")))
               (pair? held))))
    (let-go)
    (let ((ended (ends-within building (if chattering? 100 45)
                              (and chattering? (map cdr held)))))
      (expect "the build does not wait for the stranger" ended)
      ;; Then the daemon sees the end of the log after all.
      (for-each (lambda (entry) (false-if-exception (close-port (cdr entry))))
                held)
      (unless ended (waitpid building))
      (expect "the build succeeds" (eq? #t ended)))
    (expect "the output is valid" (valid-path? store (output drv)))
    (expect "the build log says why it ends"
            (string-contains (contents said) "holds its log open"))
    (expect "the daemon names who holds it"
            (string-contains
             (contents (string-append (getenv "GUIX_STATE_DIRECTORY")
                                      "/../../daemon.log"))
             (format #f " ~a (" (getpid))))))
 ;; A client which does not read for longer than a log is waited for: what the
 ;; builder wrote before it ended is all in the log and reaches the client, and
 ;; nobody is said to hold the log.
 ((string=? case-name "stopped-client")
  (let* ((count-of-lines 6000)
         (drv (make (string-append "echo done > \"$out\"
while [ ! -e " go " ]; do " (wait-on-tick) "; done
pad=$(printf '%0120d' 0)
for ((i = 0; i < " (number->string count-of-lines) "; i++)); do
  printf '%06d %s\\n' $i $pad
done\n")))
         (said (string-append inputs "/signals/said-" case-name))
         (text (string-append inputs "/signals/log-" case-name))
         (building (client-saying drv said))
         (builder #f))
    ;; The builder's pipe is made as large as can be asked for (F_SETPIPE_SZ),
    ;; so that it can end with most of what it wrote still in there.
    (expect "the builder runs"
            (wait-until
             (lambda ()
               (let ((held (take-logs (string-append "-outputs-" case-name
                                                     ".sh"))))
                 (and (pair? held)
                      (begin
                        (fcntl (cdar held) 1031 (* 1024 1024))
                        (for-each (lambda (entry) (close-port (cdr entry)))
                                  held)
                        (set! builder (caar held))
                        #t))))))
    (kill building SIGSTOP)
    (let-go)
    (expect "the builder ends while the client does not read"
            (wait-until
             (lambda ()
               (not (false-if-exception
                     (readlink (string-append "/proc/" builder "/exe")))))))
    (let ((end (+ (current-time) 67)))
      (let wait ()
        (when (< (current-time) end)
          (sleep 1)
          (wait))))
    (kill building SIGCONT)
    (expect "the build succeeds" (eq? #t (ends-within building 60 #f)))
    (let ((base (basename (derivation-file-name drv))))
      (system (string-append "gzip -dc '" (getenv "GUIX_LOG_DIRECTORY")
                             "/drvs/" (string-take base 2) "/"
                             (string-drop base 2) ".gz' >'" text "'")))
    (for-each
     (lambda (what file)
       (let ((all (contents file))
             (end-of-line (string-append " " (make-string 120 #\0))))
         (expect (string-append "every line " what)
                 (= count-of-lines
                    (count (lambda (line) (string-suffix? end-of-line line))
                           (string-split all #\newline))))
         (expect (string-append "no holder is named " what)
                 (not (string-contains all "holds its log open")))))
     '("is in the log" "reaches the client")
     (list text said))))
 ;; The second output has a named pipe: the build fails.
 ((string=? case-name "pipe")
  (let* ((drv (make "\"$mkdir\" \"$out\"; printf x > \"$out/file\"
\"$mkdir\" \"$zz\"; \"$tar\" xf \"$input\" -C \"$zz\"\n"
                    #:outputs '("out" "zz") #:input "pipe.tar"))
         (log (and (string-suffix? "-gnu" (%current-system))
                   (open-output-string)))
         (result (if log
                     (parameterize ((current-build-output-port log))
                       (build drv))
                     (build drv))))
    (expect "the build fails for the type of the file"
            (and (string? result)
                 (if log
                     ;; A FIFO on the Hurd is a passive translator.
                     ;; The protocol error names the failed goal. The
                     ;; reason goes to the build output port.
                     (string-contains (get-output-string log)
                                      (string-append "there is a translator on `pipe' of build output `"
                                                     (output drv "zz") "'"))
                     (string-contains result "unsupported"))))
    (for-each (lambda (name)
                (let ((path (output drv name)))
                  (expect (string-append name " is not in the store")
                          (not (present? path)))
                  (expect (string-append name " is not valid")
                          (not (valid-path? store path)))))
              '("out" "zz"))))
 ;; The modes the builder chose do not reach the store.
 ((string=? case-name "modes")
  (let* ((drv (make "\"$mkdir\" \"$out\"; \"$tar\" xpf \"$input\" -C \"$out\"\n"
                    #:input "modes.tar"))
         (out (output drv)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "the output" (canonical? out #o555))
    (expect "a private file" (canonical? (string-append out "/private") #o444))
    (expect "a program" (canonical? (string-append out "/program") #o555))
    (expect "a directory" (canonical? (string-append out "/dir") #o555))
    (expect "a file in it" (canonical? (string-append out "/dir/inner") #o444))
    (for-each (lambda (name)
                (expect (string-append name " can be run")
                        (canonical? (string-append out "/" name) #o555)))
              '("run" "run2"))))
 ;; A file that is mostly a hole takes no more room in the store.
 ((string=? case-name "sparse")
  (let* ((drv (make "\"$mkdir\" \"$out\"; \"$tar\" xf \"$input\" -C \"$out\"\n"
                    #:input "sparse.tar"))
         (file (string-append (output drv) "/file")))
    (expect "the build succeeds" (eq? #t (build drv)))
    (expect "the same bytes"
            (equal? (false-if-exception (file-hash* file))
                    (file-hash* (string-append inputs "/sparse/file"))))
    (expect "the hole stays one"
            (< (* 512 (stat:blocks (lstat file))) (* 1024 1024)))))
 ;; One file under two names, and a symbolic link.
 ((string=? case-name "links")
  (let* ((drv (make "\"$mkdir\" \"$out\"; \"$tar\" xf \"$input\" -C \"$out\"\n"
                    #:input "links.tar"))
         (out (output drv)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (for-each (lambda (name)
                (let ((file (string-append out "/" name)))
                  (expect name (and (canonical? file #o444)
                                    (equal? (contents file) "a")))))
              '("a" "b"))
    (expect "the link" (equal? (readlink (string-append out "/c")) "a"))))
 ;; An output that is a symbolic link into another one.
 ((string=? case-name "sibling-link")
  (let* ((drv (make "\"$mkdir\" \"$out\"; printf x > \"$out/x\"
\"$tar\" xf \"$input\" -C \"$NIX_STORE\" --transform \"s|^link$|${lib##*/}|;s|TARGET|$out/x|\"\n"
                    #:outputs '("out" "lib") #:input "link.tar"))
         (result (build drv)))
    (expect "the build succeeds" (eq? #t result))
    (expect "the link"
            (equal? (false-if-exception (readlink (output drv "lib")))
                    (string-append (output drv) "/x")))))
 ;; What is in the store when a build has ended are files of the daemon's own
 ;; making, not the ones the builder worked on.  Without the sandbox, where the
 ;; builder works in the store, that can be watched.
 ((string=? case-name "new-files")
  (let* ((drv (make (string-append "\"$mkdir\" \"$out\"; echo partial > \"$out/file\"
while [ ! -e " go " ]; do " (wait-on-tick) "; done\n")))
         (out (output drv))
         (building (client drv)))
    (expect "the builder runs"
            (wait-until (lambda () (present? (string-append out "/file")))))
    (let* ((inodes (lambda ()
                     (map (lambda (file) (stat:ino (lstat file)))
                          (list out (string-append out "/file")))))
           (before (inodes)))
      (let-go)
      (expect "the build succeeds" (succeeded? building))
      (expect "new files"
              (not (any (lambda (inode) (memv inode before)) (inodes))))
      (expect "as the store keeps them"
              (canonical? (string-append out "/file") #o444)))))
 ;; A builder fails after it made a tree that is not easy to delete: nothing
 ;; is left, also when the build directory is kept.
 ((string=? case-name "failed")
  (for-each
   (lambda (keep?)
     (set-build-options store #:use-substitutes? #f #:offload? #f
                        #:keep-failed? keep?)
     (let* ((drv (make (string-append
                        (if keep? "# kept\n" "")
                        "\"$mkdir\" \"$out\"; \"$tar\" xpf \"$input\" -C \"$out\"
cd \"$out\"\n" deep "exit 1\n")
                       #:input "tree.tar"))
            (before (store-items)))
       (expect "the build fails" (string? (build drv)))
       (expect "the output is not in the store" (not (present? (output drv))))
       (expect "the store holds what it held" (equal? before (store-items)))
       (expect "what a link pointed at is there"
               (equal? (contents (string-append inputs "/sentinel/file"))
                       "keep"))))
   '(#f #t))
  (for-each delete-file-recursively (entries "goonix-build-")))
 ;; A builder takes too long.
 ((string=? case-name "timeout")
  (set-build-options store #:use-substitutes? #f #:offload? #f #:timeout 5)
  (let* ((drv (make (waiting-script)))
         (before (store-items)))
    (expect "the build fails" (string? (build drv)))
    (expect "the store holds what it held" (equal? before (store-items)))))
 ;; The client goes away while its builder runs: what that wrote goes, and the
 ;; derivation builds afterwards.
 ((string=? case-name "killed")
  (let* ((drv (make (waiting-script)))
         (out (output drv))
         (pid (client drv)))
    (expect "the builder runs"
            (wait-until (lambda () (present? (string-append out "/partial")))))
    (kill pid SIGKILL)
    (waitpid pid)
    (expect "the output goes"
            (wait-until (lambda () (not (present? out)))))
    (expect "it is not valid" (not (valid-path? store out)))
    (let-go)
    (expect "the next build succeeds" (eq? #t (build drv)))
    (expect "it holds what that made"
            (equal? (scandir out (lambda (name) (not (member name '("." "..")))))
                    '("full")))))
 ;; Another client waits for the same derivation when the first goes away.
 ((string=? case-name "killed-waiting")
  (let* ((drv (make (waiting-script)))
         (out (output drv))
         (first (client drv)))
    (expect "the builder runs"
            (wait-until (lambda () (present? (string-append out "/partial")))))
    (let ((second (client drv)))
      (sleep 2)
      (kill first SIGKILL)
      (waitpid first)
      (sleep 2)
      (let-go)
      (expect "the other client succeeds" (succeeded? second))
      (expect "the output is there"
              (and (valid-path? store out)
                   (present? (string-append out "/full")))))))
 ;; The daemon is killed while a builder runs, and that builder stays: it
 ;; writes into the store once the derivation is being built again, unless the
 ;; new daemon has ended it.  Run before the daemon is killed and after the next
 ;; one is started.
 ((string=? case-name "restarted")
  (let* ((state (string-append inputs "/restart/"))
         (drv (make (string-append "if [ ! -e " state "first ]; then
  : > " state "first
  while [ ! -e " state "second ]; do " (wait-on-tick) "; done
  \"$mkdir\" -p \"$out\"; echo left > \"$out/left\"
  : > " state "wrote
  exit 1
fi
: > " state "second
s=$SECONDS
while [ ! -e " state "wrote ] && [ $((SECONDS - s)) -lt 5 ]; do " (wait-on-tick) "; done
\"$mkdir\" \"$out\"; echo full > \"$out/full\"\n")))
         (out (output drv)))
    (if (equal? (getenv "BUILD_OUTPUTS_PHASE") "before")
        (begin
          ;; A build before it: a daemon that gave its users out in turn would
          ;; run the next one under another than the first.
          (expect "an earlier build succeeds"
                  (eq? #t (build (make "printf x > \"$out\"\n"))))
          (build drv))
        (begin
          (expect "the next build succeeds" (eq? #t (build drv)))
          (expect "it holds what that made"
                  (equal? (false-if-exception
                           (scandir out (lambda (name)
                                          (not (member name '("." ".."))))))
                          '("full")))))))
 ;; A failed check and a failed build of a missing output leave the valid
 ;; outputs, and nothing else.
 ((string=? case-name "valid")
  (let* ((drv (make (string-append "\"$mkdir\" \"$out\"; echo out > \"$out/file\"
\"$mkdir\" \"$lib\"; echo lib > \"$lib/file\"
if [ -e " go " ]; then exit 1; fi\n")
                    #:outputs '("out" "lib")))
         (out (output drv))
         (lib (output drv "lib"))
         (intact? (lambda (path text)
                    (and (valid-path? store path)
                         (equal? (false-if-exception
                                  (contents (string-append path "/file")))
                                 text)))))
    (expect "the build succeeds" (succeeded? (client drv)))
    (let-go)
    (let ((before (store-items)))
      (expect "the check fails"
              (not (succeeded? (client drv (build-mode check)))))
      (expect "out after the check" (intact? out "out\n"))
      (expect "lib after the check" (intact? lib "lib\n"))
      (expect "nothing more after the check" (equal? before (store-items))))
    (delete-paths store (list lib))
    (expect "lib is deleted" (not (present? lib)))
    (let ((before (store-items)))
      (expect "the build of lib fails" (string? (build drv)))
      (expect "out stays" (intact? out "out\n"))
      (expect "lib is not there" (not (present? lib)))
      (expect "nothing more" (equal? before (store-items))))))
 ;; --check of a content-addressed derivation with a declared hash builds it
 ;; somewhere else and leaves the valid output as it is.
 ((string=? case-name "ca-check")
  (let* ((builder (add-text-to-store store "outputs-ca-check.sh"
                                     "printf full > \"$out\"\n"))
         (drv (derivation store "outputs-ca-check" shell (list "-e" builder)
                          #:addressing 'content
                          #:hash (sha256 (string->utf8 "full"))
                          #:hash-algo 'sha256
                          #:sources (list shell builder)))
         (out (output drv)))
    (expect "the build succeeds" (eq? #t (build drv)))
    (let ((inode (stat:ino (lstat out)))
          (before (store-items)))
      (expect "the check succeeds"
              (eq? #t (build drv store (build-mode check))))
      (expect "the output is the same file"
              (and (present? out) (= inode (stat:ino (lstat out)))))
      (expect "it is valid" (valid-path? store out))
      (expect "it holds what it held"
              (equal? (false-if-exception (contents out)) "full"))
      (expect "nothing more" (equal? before (store-items))))))
 ;; A collection while --check builds a derivation again: what that writes in
 ;; the store stays.
 ((string=? case-name "checked")
  (let* ((signals (string-append inputs "/signals/"))
         (hold (string-append signals "hold"))
         (drv (make (string-append "\"$mkdir\" \"$out\"; echo one > \"$out/one\"
if [ -e " hold " ]; then
  : > " signals "waiting
  while [ ! -e " go " ]; do " (wait-on-tick) "; done
fi
echo two > \"$out/two\"\n")))
         (collector (open-connection (getenv "GUIX_DAEMON_SOCKET"))))
    (for-each (lambda (file) (false-if-exception (delete-file file)))
              (list hold (string-append signals "waiting")))
    (expect "the build succeeds" (eq? #t (build drv)))
    (call-with-output-file hold (const #t))
    (chmod hold #o644)
    (let ((checking (client drv (build-mode check))))
      (expect "the check builds"
              (wait-until
               (lambda () (present? (string-append signals "waiting")))))
      (collect-garbage collector)
      (let-go)
      (expect "the check succeeds" (succeeded? checking)))
    (delete-file hold)))
 (else (error "no such case" case-name)))

(if (null? failures)
    (format #t "~a: pass~%" case-name)
    (begin (format #t "~a: FAIL~%" case-name) (exit 1)))
