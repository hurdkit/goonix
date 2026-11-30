;; goonix: put the closure of ITEM, a store item that the daemon under test
;; lives in, into the test store of root-ci, as a system has it: each item
;; copied from the store that serves it, with the same contents (its NAR hash
;; is checked against the one recorded there) and registered valid in the
;; test database, with its references and deriver, before the test daemon
;; starts.  root-ci.sh adds the GC root.
;;
;; The closure and what is recorded of each item come from the daemon that
;; serves the store ITEM is in (GUIX_DAEMON_SOCKET or the default socket),
;; through read-only queries.
;;
;; Usage: root-ci-seed-store.scm STORE DATABASE ITEM
;;   STORE is the directory that becomes the store in the test (its
;;   /gnu/store), DATABASE the test store's database, ITEM the store item.
(use-modules (guix store)
             (guix store database)
             (guix serialization)
             (guix base16)
             (gcrypt hash)
             (rnrs bytevectors)
             (rnrs io ports)
             (ice-9 match)
             (srfi srfi-1)
             (srfi srfi-11))

(define (nar-sha256 file)
  "Return the SHA256 of the NAR of FILE and the NAR's size."
  (let-values (((port get-hash) (open-sha256-port)))
    (write-file file port)
    (force-output port)
    (let ((hash (get-hash))
          (size (port-position port)))
      (close-port port)
      (values hash size))))

(define (main store-directory database item)
  (with-store host
    (let* ((closure (requisites host (list item)))
           (infos (map (lambda (path) (cons path (query-path-info host path)))
                       closure))
           (info (lambda (path) (assoc-ref infos path))))
      (define (references path)
        (path-info-references (info path)))
      (define order
        ;; Leaves first: a reference must be valid before its referrer.
        ;; Store items refer to no cycle but themselves.
        (let loop ((stack closure) (seen '()) (order '()))
          (match stack
            (() (reverse order))
            ((top . below)
             (if (member top seen)
                 (loop below seen order)
                 (let ((missing (remove (lambda (reference)
                                          (or (string=? reference top)
                                              (member reference seen)))
                                        (references top))))
                   (if (null? missing)
                       (loop below (cons top seen) (cons top order))
                       (loop (append missing stack) seen order))))))))
      (format #t "seeding ~a items of the closure of ~a~%"
              (length order) item)
      (for-each
       (lambda (path)
         (let ((target (string-append store-directory "/" (basename path))))
           (unless (false-if-exception (lstat target))
             (unless (zero? (system* "cp" "-a" "--no-preserve=ownership"
                                     path target))
               (error "cannot copy" path)))))
       order)
      (with-database database db
        (for-each
         (lambda (path)
           (let ((recorded (info path))
                 (copy (string-append store-directory "/" (basename path))))
             (let-values (((hash size) (nar-sha256 copy)))
               (unless (bytevector=? hash (path-info-hash recorded))
                 (error "the copy differs from the item it was made from" path))
               (register-valid-path db
                                    #:path path
                                    #:references (references path)
                                    #:deriver (match (path-info-deriver recorded)
                                                ((or #f "") #f)
                                                (deriver deriver))
                                    #:hash (string-append
                                            "sha256:"
                                            (bytevector->base16-string hash))
                                    #:nar-size size))))
         order))
      (format #t "seeded ~a items, each registered valid with the NAR hash \
recorded for it~%" (length order)))))

(match (command-line)
  ((_ store-directory database item)
   (main store-directory database item)))
