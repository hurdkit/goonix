;;; goonix: the root image must fit its dense store database.
(define-module (test-image-size)
  #:use-module (gnu build image)
  #:use-module (gnu image)
  #:use-module ((guix build utils) #:select (mkdir-p))
  #:use-module ((guix utils) #:select (call-with-temporary-directory))
  #:use-module (rnrs bytevectors)
  #:use-module (ice-9 binary-ports)
  #:use-module (srfi srfi-64))

(test-begin "image-size")

(test-assert "guessed root image includes the store database"
  (call-with-temporary-directory
   (lambda (work)
     (let ((root (string-append work "/root"))
           (target (string-append work "/root.img")))
       (mkdir-p (string-append root "/var/guix/db"))
       (call-with-output-file (string-append root "/var/guix/db/db.sqlite")
         (lambda (port)
           ;; Dense, unlike a sparse file whose blocks mke2fs need not copy.
           (let ((block (make-bytevector 1048576 65)))
             (put-bytevector port block)
             (put-bytevector port block))))
       (make-partition-image '(guess "ext4" () "root" #f (boot))
                             target root)
       (> (stat:size (stat target)) (* 2 1024 1024))))))

(test-end "image-size")
