;;; goonix: file lists kept on disk by guix publish.
;;; GNU Guix --- Functional package management for GNU
;;; Copyright © 2026 goonix contributors
;;;
;;; This file is part of GNU Guix.
;;;
;;; GNU Guix is free software: you can redistribute it and/or modify it
;;; under the terms of the GNU General Public License as published by
;;; the Free Software Foundation, either version 3 of the License, or
;;; (at your option) any later version.

;; Avoid interference.
(unsetenv "http_proxy")

(define-module (test-ca-files-cache)
  #:use-module (guix scripts publish)
  #:use-module (guix tests)
  #:use-module (guix store)
  #:use-module (guix derivations)
  #:use-module (guix packages)
  #:use-module (gnu packages bootstrap)
  #:use-module ((guix ca files)
                #:select (store-item-files file-list->string))
  #:use-module ((guix utils) #:select (call-with-temporary-directory))
  #:use-module (web client)
  #:use-module (web response)
  #:use-module (rnrs bytevectors)
  #:use-module (rnrs io ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-64)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 match))

;;; Commentary:
;;;
;;; The file list of a store item (/goonix/files/ITEM) used to be made by the
;;; request, in the publisher's one request thread: a large item held every
;;; other answer until its walk was done.  With `guix publish --cache', and
;;; without it when GOONIX_FILE_LIST_CACHE names a directory, the list is made
;;; once by a worker and kept: the request that finds none gets a 404 marked
;;; X-Baking at once, the next ones get the kept file.  Without either, the
;;; list is made for each request, as before.
;;;
;;; Code:

(define %store
  (open-connection-for-tests))

(define-syntax-rule (with-separate-output-ports exp ...)
  ;; As in tests/publish.scm: the server threads get ports of their own.
  (with-output-to-port (duplicate-port (current-output-port) "w")
    (lambda ()
      (with-error-to-port (duplicate-port (current-error-port) "w")
        (lambda ()
          exp ...)))))

(define (start-publisher port . arguments)
  "Run guix publish on PORT with ARGUMENTS in a thread of its own."
  (with-separate-output-ports
   (call-with-new-thread
    (lambda ()
      (apply guix-publish (string-append "--port=" (number->string port))
             "-C0" "--workers=2" arguments)))))

(define (wait-until-ready port)
  (let ((conn (socket PF_INET SOCK_STREAM 0)))
    (let loop ()
      (unless (false-if-exception
               (connect conn AF_INET (inet-pton AF_INET "127.0.0.1") port))
        (usleep 100000)
        (loop)))
    (close-port conn)))

(define (eventually? thunk)
  "Whether THUNK returns true within a while, asked again and again."
  (let loop ((tries 600))
    (cond ((thunk) #t)
          ((zero? tries) #f)
          (else (usleep 100000) (loop (- tries 1))))))

(define (get port route)
  "GET ROUTE from the publisher on PORT; return the response and the body as
a bytevector (or #f)."
  (http-get (string-append "http://localhost:" (number->string port) route)
            #:decode-body? #f))

(define (list-route item)
  (string-append "/goonix/files/" (basename item)))

(define (narinfo-route item)
  (string-append "/" (store-path-hash-part item) ".narinfo"))

(define (code port route)
  (call-with-values (lambda () (get port route))
    (lambda (response body) (response-code response))))

(define (body port route)
  (call-with-values (lambda () (get port route))
    (lambda (response body) body)))

(define (baking-404? response)
  "Whether RESPONSE is the 404 of a list not made yet: marked X-Baking, with
a short Cache-Control."
  (and (= 404 (response-code response))
       (assq-ref (response-headers response) 'x-baking)
       (match (assq-ref (response-headers response) 'cache-control)
         ((('max-age . ttl)) (< ttl 3600))
         (_ #f))))

(define (read-bytes file)
  (call-with-input-file file get-bytevector-all #:binary #t))

(define* (add-tree name #:key (symlinks 1))
  "Add to the store a tree with files, an empty directory and SYMLINKS
symlinks, with content of its own; return the store item."
  (call-with-temporary-directory
   (lambda (directory)
     (let ((root (string-append directory "/" name)))
       (mkdir root)
       (call-with-output-file (string-append root "/a")
         (lambda (port) (display (random-text) port)))
       (mkdir (string-append root "/sub"))
       (call-with-output-file (string-append root "/sub/b")
         (lambda (port) (display "beta" port)))
       (mkdir (string-append root "/empty"))
       (for-each (lambda (i)
                   (symlink "../a" (string-append root "/sub/l"
                                                  (number->string i))))
                 (iota symlinks))
       (add-to-store %store name #t "sha256" root)))))

(define (list-file directory item)
  (string-append directory "/" (basename item)))

;; Publishers: with --cache, without it, with --cache and a short --ttl, and
;; without --cache but with a directory of lists (GOONIX_FILE_LIST_CACHE).
(define %cache (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp")
                                       "/goonix-list-cache-XXXXXX")))
(define %cache/ttl (string-append %cache "/ttl"))
(define %lists-only (string-append %cache "/lists-only"))
(mkdir %cache/ttl)
(mkdir %lists-only)

(start-publisher 6810 (string-append "--cache=" %cache "/cache"))
(start-publisher 6811)
(start-publisher 6812 (string-append "--cache=" %cache/ttl) "--ttl=1s")
(define %file-list-cache
  ;; GOONIX_FILE_LIST_CACHE, as the parameter (guix ca files) reads it into;
  ;; looked up here so that this file also runs against a (guix ca files)
  ;; without it, whose publisher then keeps no lists.
  (false-if-exception
   (module-ref (resolve-interface '(guix ca files)) '%file-list-cache)))
(with-separate-output-ports
 (call-with-new-thread
  (lambda ()
    (if %file-list-cache
        (parameterize ((%file-list-cache %lists-only))
          (guix-publish "--port=6813" "-C0"))
        (guix-publish "--port=6813" "-C0")))))
(for-each wait-until-ready '(6810 6811 6812 6813))

(define %lists
  (string-append %cache "/cache/goonix-files"))

(test-begin "ca-files-cache")

(let* ((item     (add-tree "list-cache-item"))
       (uncached (body 6811 (list-route item))))
  (test-assert "without --cache: the list is made for the request"
    (bytevector=? (string->utf8 (file-list->string (store-item-files item)))
                  uncached))
  (test-assert "with --cache: the first request gets a 404 marked X-Baking"
    (call-with-values (lambda () (get 6810 (list-route item)))
      (lambda (response body) (baking-404? response))))
  (test-assert "with --cache: a worker keeps the list on disk"
    (eventually? (lambda () (file-exists? (list-file %lists item)))))
  (test-assert "the kept list is the list made for a request, byte for byte"
    (and (file-exists? (list-file %lists item))
         (bytevector=? uncached (read-bytes (list-file %lists item)))))
  (test-assert "the next request gets the kept list"
    (call-with-values (lambda () (get 6810 (list-route item)))
      (lambda (response body)
        (and (= 200 (response-code response))
             (bytevector=? uncached body)))))
  ;; Change a file of the item: a walk would now give another list, so an
  ;; answer equal to the first list did not walk the item again.
  (let ((file (string-append item "/a")))
    (chmod file #o644)
    (call-with-output-file file
      (lambda (port) (display "changed after the list was kept" port))))
  (test-assert "a walk of the changed item gives another list"
    (not (bytevector=? uncached (body 6811 (list-route item)))))
  (test-assert "the kept list is served without walking the item again"
    (call-with-values (lambda () (get 6810 (list-route item)))
      (lambda (response body)
        (and (= 200 (response-code response))
             (bytevector=? uncached body))))))

(let ((item (add-tree "list-cache-symlinks" #:symlinks 20000))
      (list-answer #f))
  ;; A list request and a narinfo request at the same time: the list request
  ;; leaves the walk to a worker, and both are answered.
  (let ((lister (call-with-new-thread
                 (lambda ()
                   (call-with-values (lambda () (get 6810 (list-route item)))
                     (lambda (response body) (set! list-answer response)))))))
    (test-equal "a narinfo asked at the same time as the list is answered"
      200
      (code 6810 (narinfo-route item)))
    (join-thread lister)
    (test-assert "the list request of an item with many symlinks does not walk it"
      (and list-answer (baking-404? list-answer))))
  (test-assert "its list is kept afterwards"
    (eventually? (lambda () (= 200 (code 6810 (list-route item)))))))

(let ((item (add-tree "list-cache-expiry"))
      (narinfo (lambda (item)
                 (string-append %cache/ttl "/none/" (basename item) ".narinfo")))
      (nar (lambda (item)
             (string-append %cache/ttl "/none/" (basename item) ".nar")))
      (lists (string-append %cache/ttl "/goonix-files")))
  (code 6812 (narinfo-route item))
  (code 6812 (list-route item))
  (test-assert "with --ttl: the narinfo, the NAR and the list are kept"
    (eventually? (lambda ()
                   (and (file-exists? (narinfo item))
                        (file-exists? (nar item))
                        (file-exists? (list-file lists item))))))
  (test-assert "the item leaves the store"
    (member item (delete-paths %store (list item))))
  (sleep 2)
  ;; Expired entries are removed when something new is kept: a narinfo for
  ;; the narinfos and NARs, a list for the lists.
  (let ((other (add-tree "list-cache-expiry-other")))
    (code 6812 (narinfo-route other))
    (code 6812 (list-route other))
    (test-assert "once the item is gone, its narinfo, NAR and list expire together"
      (eventually? (lambda ()
                     (not (or (file-exists? (narinfo item))
                              (file-exists? (nar item))
                              (file-exists? (list-file lists item)))))))
    (test-assert "the lists of items still in the store stay"
      (file-exists? (list-file lists other)))))

(let ((item (add-tree "list-cache-lists-only")))
  (test-assert "lists only: the first request gets a 404 marked X-Baking"
    (call-with-values (lambda () (get 6813 (list-route item)))
      (lambda (response body) (baking-404? response))))
  (test-assert "lists only: the list is kept, and nothing else"
    (and (eventually? (lambda () (file-exists? (list-file %lists-only item))))
         (equal? (list (basename item))
                 (scandir %lists-only
                          (lambda (name)
                            (not (or (string-prefix? "." name)
                                     (string=? name "last-expiry-cleanup"))))))))
  (test-assert "lists only: the next request gets the kept list"
    (call-with-values (lambda () (get 6813 (list-route item)))
      (lambda (response body)
        (and (= 200 (response-code response))
             (bytevector=? (read-bytes (list-file %lists-only item))
                           body)))))
  (test-equal "lists only: narinfos are made at once, as without a cache"
    200
    (code 6813 (narinfo-route item))))

;;; A kept list is for the item as it was registered when the list was made.
;;; An item of the same name can be collected and built again with other
;;; content when its build is not reproducible; the list of the earlier item
;;; would then name files the new one does not have.

(define (non-reproducible-derivation name)
  "An input-addressed derivation whose output differs from one build to the
next: the same store item, with other content."
  (let* ((guile-drv (package-derivation %store %bootstrap-guile))
         (guile (string-append (derivation->output-path guile-drv)
                               "/bin/guile")))
    (derivation %store name guile
                '("--no-auto-compile" "-c"
                  "(let ((out (getenv \"out\")))
                     (mkdir out)
                     (call-with-output-file (string-append out \"/stamp\")
                       (lambda (port) (write (gettimeofday) port)))
                     (call-with-output-file (string-append out \"/same\")
                       (lambda (port) (display \"same\" port))))")
                #:inputs (list (derivation-input guile-drv))
                #:addressing 'input)))

(let* ((drv  (non-reproducible-derivation "list-cache-rebuilt"))
       (item (derivation->output-path drv))
       (file (list-file %lists-only item)))
  (build-derivations %store (list drv))
  (code 6813 (list-route item))
  (test-assert "lists only: the list of the first build is kept"
    (eventually? (lambda () (file-exists? file))))
  (test-assert "the item leaves the store"
    (member item (delete-paths %store (list item))))
  ;; Built again a while later: registered after the kept list was made.
  (sleep 2)
  (build-derivations %store (list drv))
  (let ((current (body 6811 (list-route item))))
    (test-assert "the item built again has other content"
      (not (bytevector=? current (read-bytes file))))
    (test-assert "lists only: a list kept for an earlier build is not served"
      (call-with-values (lambda () (get 6813 (list-route item)))
        (lambda (response body) (baking-404? response))))
    (test-assert "lists only: the list is made again for the item as it is"
      (eventually? (lambda ()
                     (and (file-exists? file)
                          (bytevector=? current (read-bytes file))))))
    (test-assert "lists only: the list made again is served"
      (call-with-values (lambda () (get 6813 (list-route item)))
        (lambda (response body)
          (and (= 200 (response-code response))
               (bytevector=? current body)))))))

;;; Making a list can fail (an item that vanishes or cannot be read, a full
;;; disk); the temporary file it was written to must not stay behind, since
;;; expiry only looks at kept lists.

(let ((unreadable (add-tree "list-cache-unreadable"))
      (after (add-tree "list-cache-after-unreadable")))
  (chmod (string-append unreadable "/sub") 0)
  ;; One worker, in order: once the second list is kept, the first one has
  ;; been tried.
  (code 6813 (list-route unreadable))
  (code 6813 (list-route after))
  (test-assert "lists only: the list asked for next is kept"
    (eventually? (lambda () (file-exists? (list-file %lists-only after)))))
  (test-assert "lists only: a list that could not be made leaves no temporary file"
    (not (any (lambda (name)
                (string-prefix? (string-append ".tmp-" (basename unreadable))
                                name))
              (scandir %lists-only))))
  (test-assert "lists only: and no list"
    (not (file-exists? (list-file %lists-only unreadable))))
  (chmod (string-append unreadable "/sub") #o555))

(test-end "ca-files-cache")
