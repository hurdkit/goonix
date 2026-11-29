;; The builder of sandbox-environment.scm.  The bootstrap Guile runs it in
;; the build chroot, so it uses only what that Guile has; it writes to $out,
;; one line per fact, what the builder sees there, and the results of the
;; checks of /dev that builders rely on.  Facts are written as they are: sandbox-environment.scm
;; normalises what legitimately differs between daemons and runs.
;;
;; Line formats:
;;   entry PATH DESCRIPTION      lstat of PATH: type, mode, owner, link target
;;   file PATH N TEXT            line N of the file PATH
;;   mountinfo LINE              a line of /proc/self/mountinfo
;;   status KEY VALUE            a line of /proc/self/status
;;   proc NAME VALUE             another fact of the process
;;   env NAME=VALUE              the environment, sorted
;;   fd N TARGET FLAGS           an open descriptor
;;   check NAME ok|FAIL REASON   a check of what builders do with /dev
(use-modules (ice-9 rdelim) (srfi srfi-1))

(define lines '())

(define (emit . fields)
  (set! lines
        (cons (string-join (map (lambda (field)
                                  (if (string? field)
                                      field
                                      (object->string field)))
                                fields)
                           " ")
              lines)))

(define (error-text key args)
  (if (eq? key 'system-error)
      (strerror (system-error-errno (cons key args)))
      (object->string (cons key args))))

(define (read-file file)
  (call-with-input-file file
    (lambda (port)
      (let ((text (read-delimited "" port)))
        (if (eof-object? text) "" text)))))

(define (file-lines file)
  (let ((text (read-file file)))
    (filter (lambda (line) (not (string-null? line)))
            (string-split text #\newline))))

(define (safely thunk)
  (catch #t thunk
    (lambda (key . args) (string-append "error: " (error-text key args)))))

(define (path-append directory name)
  (if (string=? directory "/")
      (string-append "/" name)
      (string-append directory "/" name)))

(define (describe file)
  (catch 'system-error
    (lambda ()
      (let* ((st (lstat file))
             (type (stat:type st)))
        (string-append
         "type=" (symbol->string type)
         " mode=" (number->string (stat:perms st) 8)
         " uid=" (number->string (stat:uid st))
         " gid=" (number->string (stat:gid st))
         (if (eq? type 'symlink)
             (string-append " target=" (readlink file))
             "")
         (if (memq type '(char-special block-special))
             (string-append " rdev=" (number->string (stat:rdev st)))
             "")
         (if (eq? type 'regular)
             (string-append " size=" (number->string (stat:size st)))
             ""))))
    (lambda args
      (string-append "missing: " (strerror (system-error-errno args))))))

(define (directory-entries directory)
  (let ((stream (opendir directory)))
    (let loop ((entries '()))
      (let ((entry (readdir stream)))
        (if (eof-object? entry)
            (begin
              (closedir stream)
              (sort entries string<?))
            (loop (if (member entry '("." ".."))
                      entries
                      (cons entry entries))))))))

(define (list-directory directory)
  (emit "entry" directory (describe directory))
  (catch 'system-error
    (lambda ()
      (for-each (lambda (name)
                  (let ((file (path-append directory name)))
                    (emit "entry" file (describe file))))
                (directory-entries directory)))
    (lambda args
      (emit "listing" directory
            (string-append "error: " (strerror (system-error-errno args)))))))

(define (record-file file)
  (catch 'system-error
    (lambda ()
      (let loop ((n 1) (rest (file-lines file)))
        (unless (null? rest)
          (emit "file" file n (car rest))
          (loop (+ n 1) (cdr rest)))))
    (lambda args
      (emit "file" file 0
            (string-append "error: " (strerror (system-error-errno args)))))))

(define (ancestors directory)
  ;; "/a/b/c" -> ("/a" "/a/b" "/a/b/c")
  (let loop ((parts (filter (lambda (part) (not (string-null? part)))
                            (string-split directory #\/)))
             (prefix "")
             (result '()))
    (if (null? parts)
        (reverse result)
        (let ((next (string-append prefix "/" (car parts))))
          (loop (cdr parts) next (cons next result))))))

(define (mounted-at? point type)
  (let loop ((rest (file-lines "/proc/self/mountinfo")))
    (and (pair? rest)
         (let* ((fields (string-split (car rest) #\space))
                (separator (member "-" fields)))
           (or (and (> (length fields) 4)
                    (string=? (list-ref fields 4) point)
                    separator
                    (pair? (cdr separator))
                    (string=? (cadr separator) type))
               (loop (cdr rest)))))))

;;; The process.

(emit "proc" "pid" (getpid))
(emit "proc" "ppid" (getppid))
(emit "proc" "pgrp" (getpgrp))
(emit "proc" "sid" (safely (lambda () (getsid 0))))
(emit "proc" "uid" (getuid))
(emit "proc" "euid" (geteuid))
(emit "proc" "gid" (getgid))
(emit "proc" "egid" (getegid))
(emit "proc" "groups"
      (string-join (map number->string (sort (vector->list (getgroups)) <)) ","))
(emit "proc" "umask" (number->string (umask) 8))
(emit "proc" "cwd" (getcwd))
(emit "proc" "cmdline"
      (safely (lambda ()
                (string-join (filter (lambda (s) (not (string-null? s)))
                                     (string-split (read-file "/proc/self/cmdline")
                                                   #\nul))
                             " "))))
(for-each (lambda (name)
            (emit "proc" name
                  (safely (lambda ()
                            (string-join (file-lines
                                          (string-append "/proc/self/" name))
                                         " | ")))))
          '("personality" "oom_score_adj" "uid_map" "gid_map" "setgroups"))
(for-each (lambda (line) (emit "proc" "limit" line))
          (catch #t (lambda () (file-lines "/proc/self/limits"))
            (lambda (key . args) (list (error-text key args)))))
(let ((keys '("Umask" "Tgid" "Pid" "PPid" "TracerPid" "Uid" "Gid" "Groups"
              "NStgid" "NSpid" "NSpgid" "NSsid" "SigPnd" "ShdPnd" "SigBlk"
              "SigIgn" "SigCgt" "CapInh" "CapPrm" "CapEff" "CapBnd" "CapAmb"
              "NoNewPrivs" "Seccomp" "Seccomp_filters"
              "Speculation_Store_Bypass" "SpeculationIndirectBranch"
              "Cpus_allowed_list" "Mems_allowed_list")))
  (for-each (lambda (line)
              (let ((colon (string-index line #\:)))
                (when (and colon (member (substring line 0 colon) keys))
                  (emit "status" (substring line 0 colon)
                        (string-trim-both (substring line (+ colon 1)))))))
            (file-lines "/proc/self/status")))

;;; Names and the kernel.

(emit "proc" "hostname" (gethostname))
(emit "proc" "domainname"
      (safely (lambda () (string-trim-both (read-file "/proc/sys/kernel/domainname")))))
(let ((name (uname)))
  (emit "proc" "uname-sysname" (utsname:sysname name))
  (emit "proc" "uname-nodename" (utsname:nodename name))
  (emit "proc" "uname-release" (utsname:release name))
  (emit "proc" "uname-machine" (utsname:machine name)))
(for-each (lambda (line)
            (let ((colon (string-index line #\:)))
              (when colon
                (emit "proc" "interface"
                      (string-trim-both (substring line 0 colon))))))
          (catch #t (lambda () (cddr (file-lines "/proc/net/dev")))
            (lambda _ '())))
(for-each (lambda (line) (emit "proc" "inet6" line))
          (catch #t (lambda () (file-lines "/proc/net/if_inet6"))
            (lambda _ '())))
(emit "proc" "tty-open"
      (catch 'system-error
        (lambda () (close-port (open "/dev/tty" O_RDWR)) "ok")
        (lambda args (strerror (system-error-errno args)))))

;;; The environment.

(for-each (lambda (variable) (emit "env" variable))
          (sort (environ) string<?))

;;; Descriptors, listed before any check opens one.

(let ((descriptors (sort (map string->number (directory-entries "/proc/self/fd")) <)))
  (for-each (lambda (n)
              (catch 'system-error
                (lambda ()
                  (let* ((name (number->string n))
                         (target (readlink (string-append "/proc/self/fd/" name)))
                         (flags (filter (lambda (line) (string-prefix? "flags:" line))
                                        (file-lines (string-append "/proc/self/fdinfo/"
                                                                   name)))))
                    (emit "fd" name target
                          (if (pair? flags) (car flags) "flags: ?"))))
                (lambda _ #t)))             ;the descriptor of the listing itself
            descriptors))

;;; The file system.

(define store (or (getenv "NIX_STORE") "/gnu/store"))

(for-each list-directory
          (append '("/" "/dev" "/dev/pts" "/dev/shm" "/etc" "/tmp")
                  (ancestors store)
                  (list (getcwd))))
(for-each record-file '("/etc/passwd" "/etc/group" "/etc/hosts"))
(for-each (lambda (line) (emit "mountinfo" line))
          (file-lines "/proc/self/mountinfo"))

;;; What builders do with /dev.

(define (check name thunk)
  (emit "check" name
        (catch #t
          (lambda ()
            (let ((result (thunk)))
              (if (eq? result #t)
                  "ok"
                  (string-append "FAIL " (object->string result)))))
          (lambda (key . args)
            (string-append "FAIL " (error-text key args))))))

(define (through-pipe-as fd write-side? body)
  ;; Run BODY with FD replaced by a side of a new pipe: the write side when
  ;; WRITE-SIDE?, else the read side.  BODY gets the other side's port.
  (let* ((ends (pipe))
         (read-end (car ends))
         (write-end (cdr ends))
         (saved (dup->fdes fd)))
    (dynamic-wind
      (lambda ()
        (dup2 (fileno (if write-side? write-end read-end)) fd))
      (lambda ()
        (body (if write-side? read-end write-end)
              (lambda ()                ;restore FD, close the borrowed side
                (dup2 saved fd)
                (close-port (if write-side? write-end read-end)))))
      (lambda ()
        (dup2 saved fd)
        (close-fdes saved)
        (false-if-exception (close-port read-end))
        (false-if-exception (close-port write-end))))))

;; `cc -E /dev/stdin < pipe', as hurd-9pfs's build does through mig.
(check "stdin-pipe"
       (lambda ()
         (through-pipe-as 0 #f
           (lambda (write-end restore)
             (display "through /dev/stdin\n" write-end)
             (close-port write-end)
             (let* ((port (open "/dev/stdin" O_RDONLY))
                    (line (read-line port)))
               (close-port port)
               (or (equal? line "through /dev/stdin") line))))))

(define (check-output name fd file)
  (check name
         (lambda ()
           (through-pipe-as fd #t
             (lambda (read-end restore)
               (let ((port (open file O_WRONLY)))
                 (display (string-append "through " file "\n") port)
                 (close-port port))
               (restore)
               (let ((line (read-line read-end)))
                 (or (equal? line (string-append "through " file)) line)))))))

(check-output "stdout" 1 "/dev/stdout")
(check-output "stderr" 2 "/dev/stderr")

(check "dev-fd"
       (lambda ()
         (call-with-output-file "dev-fd-probe"
           (lambda (port) (display "through /dev/fd\n" port)))
         (let* ((port (open "dev-fd-probe" O_RDONLY))
                (other (open (string-append "/dev/fd/" (number->string (fileno port)))
                             O_RDONLY))
                (line (read-line other)))
           (close-port other)
           (close-port port)
           (delete-file "dev-fd-probe")
           (or (equal? line "through /dev/fd") line))))

(check "dev-fd-pipe"
       (lambda ()
         (let* ((ends (pipe))
                (read-end (car ends))
                (write-end (cdr ends)))
           (display "through /dev/fd and a pipe\n" write-end)
           (close-port write-end)
           (let* ((port (open (string-append "/dev/fd/" (number->string (fileno read-end)))
                              O_RDONLY))
                  (line (read-line port)))
             (close-port port)
             (close-port read-end)
             (or (equal? line "through /dev/fd and a pipe") line)))))

(check "dev-shm"
       (lambda ()
         (let ((file "/dev/shm/sandbox-environment-probe"))
           (call-with-output-file file
             (lambda (port) (display "through /dev/shm\n" port)))
           (let ((line (call-with-input-file file read-line)))
             (delete-file file)
             (cond ((not (equal? line "through /dev/shm")) line)
                   ((not (mounted-at? "/dev/shm" "tmpfs")) "/dev/shm is not a tmpfs")
                   (else #t))))))

(check "ptmx"
       (lambda ()
         (close-port (open "/dev/ptmx" O_RDWR))
         #t))

(call-with-output-file (getenv "out")
  (lambda (port)
    (for-each (lambda (line) (display line port) (newline port))
              (reverse lines))))
