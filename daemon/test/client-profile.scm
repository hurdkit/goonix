;;; A client of client-profile.sh: connect to the daemon at WHERE as the user
;;; with the id UID and send it this client's options.
;;;
;;; Usage: client-profile.scm UID WHERE

(use-modules (guix store)
             (guix build syscalls)
             (guix build utils)
             (web uri)
             (ice-9 match)
             (ice-9 threads))

(match (cdr (command-line))
  ((uid where)
   ;; Everything is loaded before the user changes: the new one need not be
   ;; able to read this tree.
   (let ((uid (string->number uid)))
     (setgid uid)
     (setuid uid)
     (let ((store (open-connection where)))
       (set-build-options store #:use-substitutes? #f)
       (close-connection store)))))
