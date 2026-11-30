;;; goonix: CA-7 file-level sharing — file list, hash and assembly.
;;; GNU Guix --- Functional package management for GNU
;;; Copyright © 2026 goonix contributors
;;;
;;; This file is part of GNU Guix.
;;;
;;; GNU Guix is free software: you can redistribute it and/or modify it
;;; under the terms of the GNU General Public License as published by
;;; the Free Software Foundation, either version 3 of the License, or
;;; (at your option) any later version.

(define-module (test-ca-files)
  #:use-module (guix ca files)
  #:use-module (guix hash)
  #:use-module (guix base32)
  #:use-module ((guix build utils) #:select (mkdir-p))
  #:use-module ((guix utils) #:select (call-with-temporary-directory))
  #:use-module ((guix serialization) #:select (write-file))
  #:use-module ((guix tests) #:select (mock))
  #:use-module ((gcrypt hash) #:select (sha256))
  #:use-module ((web uri) #:select (uri-path uri-query uri-fragment
                                    split-and-decode-uri-path))
  #:use-module ((ice-9 binary-ports) #:select (open-bytevector-output-port))
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 match)
  #:use-module (ice-9 textual-ports)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-64))

;;; Commentary:
;;;
;;; The file-level substitution mechanism: a store item's files are listed
;;; with their NAR hashes (the hash .links keys on); a client assembles the
;;; tree fetching only files whose hash is not already in .links.  These tests
;;; exercise the list / hash / assembly logic on temporary trees, without a
;;; server.
;;;
;;; Code:

(test-begin "ca-files")

(define (make-tree root files)
  "Create FILES, an alist of (relative-path . content), under ROOT."
  (for-each (lambda (entry)
              (let ((path (car entry)) (content (cdr entry)))
                (let ((full (string-append root "/" path)))
                  (mkdir-p (dirname full))
                  (call-with-output-file full
                    (lambda (p) (display content p))))))
            files))

(define (read-all file) (call-with-input-file file get-string-all))

(test-group "file list and round trip"
  (call-with-temporary-directory
   (lambda (root)
     (make-tree root '(("a" . "alpha") ("sub/b" . "beta") ("sub/c" . "gamma")))
     (let* ((files (store-item-files root))
            (paths (map car files)))
       (test-equal "lists every file, sorted"
         '("a" "sub/b" "sub/c") paths)
       (test-assert "every entry has a nix-base32 hash and a size"
         (every (match-lambda
                  ((path type hash size)
                   (and (memq type '(regular executable symlink))
                        (= 52 (string-length hash))
                        (integer? size))))
                files))
       (test-equal "round trips through string"
         files
         (string->file-list (file-list->string files)))))))

(test-group "the hash is the .links NAR hash"
  (call-with-temporary-directory
   (lambda (root)
     (let ((file (string-append root "/f")))
       (call-with-output-file file (lambda (p) (display "content" p)))
       (chmod file #o444)
       (let ((entry (car (store-item-files root))))
         (test-equal "regular file hash matches file-hash* recursive"
           (bytevector->nix-base32-string (file-hash* file #:recursive? #t))
           (caddr entry))
         (test-eq "regular file type" 'regular (cadr entry)))
       (chmod file #o555)
       (let ((entry (car (store-item-files root))))
         (test-eq "executable file type" 'executable (cadr entry))
         (test-assert "execute bit changes the hash"
           (not (string=? (caddr entry)
                          (bytevector->nix-base32-string
                           (file-hash* file #:recursive? #f))))))))))

(test-group "assembly fetches only files not in .links"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src"))
           (links (string-append root "/links"))
           (dst (string-append root "/dst")))
       (mkdir src) (mkdir links) (mkdir dst)
       (make-tree src '(("a" . "alpha") ("sub/b" . "beta") ("sub/c" . "gamma")))
       (let* ((files (store-item-files src))
              ;; Put "a" and "sub/b" into .links (hard links), leave "sub/c".
              (hash-a (caddr (assoc "a" files)))
              (hash-b (caddr (assoc "sub/b" files))))
         (link (string-append src "/a") (string-append links "/" hash-a))
         (link (string-append src "/sub/b") (string-append links "/" hash-b))
         (let* ((fetched-files '())
                (n (assemble-file-tree
                    files dst
                    (lambda (entry)
                      (set! fetched-files (cons (car entry) fetched-files))
                      ;; Fetch from src (the "server"): return an input port.
                      (open-input-file (string-append src "/" (car entry))))
                    #:links-dir links)))
           (test-equal "exactly one file fetched (the one not in .links)"
             1 n)
           (test-equal "the fetched file is sub/c"
             '("sub/c") fetched-files)
           (test-assert "the assembled tree has all three files"
             (and (string=? "alpha" (read-all (string-append dst "/a")))
                  (string=? "beta" (read-all (string-append dst "/sub/b")))
                  (string=? "gamma" (read-all (string-append dst "/sub/c")))))
           (test-assert "the linked files share the .links inode"
             (and (= (stat:ino (lstat (string-append dst "/a")))
                     (stat:ino (lstat (string-append links "/" hash-a))))
                  (= (stat:ino (lstat (string-append dst "/sub/b")))
                     (stat:ino (lstat (string-append links "/" hash-b))))))))))))

(test-group "a one-file change fetches one file on re-assembly"
  (call-with-temporary-directory
   (lambda (root)
     (let ((v1 (string-append root "/v1"))
           (v2 (string-append root "/v2"))
           (links (string-append root "/links"))
           (dst1 (string-append root "/dst1"))
           (dst2 (string-append root "/dst2")))
       (for-each mkdir (list v1 v2 links dst1 dst2))
       (make-tree v1 '(("a" . "alpha") ("b" . "beta") ("c" . "gamma")))
       ;; V2 changes only "b".
       (make-tree v2 '(("a" . "alpha") ("b" . "BETA-CHANGED") ("c" . "gamma")))
       (let* ((files1 (store-item-files v1))
              (files2 (store-item-files v2))
              ;; First assembly: nothing in .links, all three fetched.
              (n1 (assemble-file-tree
                   files1 dst1
                   (lambda (entry)
                     (open-input-file (string-append v1 "/" (car entry))))
                   #:links-dir links)))
         (test-equal "first assembly fetches all three" 3 n1)
         ;; Populate .links from dst1 (as the daemon's dedup would).
         (for-each (match-lambda
                     ((path type hash size)
                      (let ((lp (string-append links "/" hash)))
                        (unless (file-exists? lp)
                          (link (string-append dst1 "/" path) lp)))))
                   files1)
         ;; Second assembly of V2: only "b" changed, so only "b" is fetched.
         (let* ((fetched '())
                (n2 (assemble-file-tree
                     files2 dst2
                     (lambda (entry)
                       (set! fetched (cons (car entry) fetched))
                       (open-input-file (string-append v2 "/" (car entry))))
                     #:links-dir links)))
           (test-equal "re-assembly after a one-file change fetches one file"
             1 n2)
           (test-equal "the fetched file is b" '("b") fetched)
           (test-assert "the changed content is present"
             (string=? "BETA-CHANGED" (read-all (string-append dst2 "/b"))))))))))

(test-group "safe-item-file refuses paths that escape the item"
  (call-with-temporary-directory
   (lambda (root)
     (let ((item (string-append root "/item"))
           (outside (string-append root "/outside")))
       (mkdir item)
       (mkdir outside)
       (call-with-output-file (string-append outside "/secret")
         (lambda (p) (display "OUTSIDE-SECRET" p)))
       (make-tree item '(("a" . "alpha") ("sub/b" . "beta")))
       ;; A mid-path symlink leading out of the item.
       (symlink outside (string-append item "/lib"))
       (test-assert "a normal file resolves"
         (string=? (string-append item "/a")
                   (safe-item-file item "a")))
       (test-assert "a nested file resolves"
         (string=? (string-append item "/sub/b")
                   (safe-item-file item "sub/b")))
       (test-assert ".. is refused"
         (not (safe-item-file item "../outside/secret")))
       (test-assert "a mid-path .. is refused"
         (not (safe-item-file item "sub/../../outside/secret")))
       (test-assert "a leading . is refused"
         (not (safe-item-file item "./a")))
       (test-assert "an empty component is refused"
         (not (safe-item-file item "sub//b")))
       (test-assert "a mid-path symlink is refused"
         (not (safe-item-file item "lib/secret")))
       (test-assert "a missing file is refused"
         (not (safe-item-file item "nope")))
       ;; A store item that IS a symlink to a directory holding a secret:
       ;; walking through it would serve the secret, so it must be refused.
       (let ((symlink-item (string-append root "/symlink-item")))
         (symlink outside symlink-item)
         (test-assert "a symlink item is refused (no walking through it)"
           (not (safe-item-file symlink-item "secret")))
         (test-assert "store-item-files lists a symlink item as itself"
           (let ((entries (store-item-files symlink-item)))
             (and (= 1 (length entries))
                  (eq? 'symlink (cadr (car entries)))
                  (string=? "" (car (car entries)))))))))))

;;; A malicious cache: the file list is untrusted.  Each bad list must be
;;; refused whole BEFORE the first write, with nothing written or chmodded
;;; outside the destination.  These fail on 4d445f5fdfb (no validation, the
;;; path/hash went straight into mkdir-p / link / chmod).
(define %good-hash (make-string 52 #\a))

(test-group "a malicious file list is refused whole, nothing written outside"
  (call-with-temporary-directory
   (lambda (root)
     (let ((dst (string-append root "/dst"))
           (outside (string-append root "/outside"))
           (links (string-append root "/links")))
       (mkdir dst) (mkdir outside) (mkdir links)
       ;; A marker file outside the destination, with a known mode.
       (call-with-output-file (string-append outside "/marker")
         (lambda (p) (display "OUTSIDE-MARKER" p)))
       (chmod (string-append outside "/marker") #o644)
       (define (entries dir)
         (scandir dir (lambda (e) (not (member e '("." ".."))))))
       (define (outside-untouched?)
         (and (string=? "OUTSIDE-MARKER"
                        (read-all (string-append outside "/marker")))
              (= #o644 (logand (stat:mode (stat (string-append outside "/marker")))
                               #o777))
              ;; No new files appeared outside.
              (equal? '("marker") (entries outside))))
       (define (refused? files)
         ;; assemble-file-tree must raise before writing anything.
         (catch #t
           (lambda ()
             (assemble-file-tree
              files dst
              (lambda (entry)
                (open-input-file (string-append outside "/marker")))
              #:links-dir links)
             #f)                            ;did NOT raise -> bad
           (lambda (k . a) #t)))            ;raised -> refused
       (test-assert "a .. path is refused"
         (refused? (list (list "../outside/evil" 'regular %good-hash 5))))
       (test-assert "nothing written outside after a .. path"
         (outside-untouched?))
       (test-assert "a hash containing / is refused"
         (refused? (list (list "a" 'regular "../../etc/shadow" 5))))
       (test-assert "a hash containing .. is refused"
         (refused? (list (list "a" 'regular
                                 (string-append ".." (make-string 50 #\a)) 5))))
       (test-assert "an unknown type is refused"
         (refused? (list (list "a" 'fifo %good-hash 5))))
       (test-assert "a wrong-length hash is refused"
         (refused? (list (list "a" 'regular (make-string 51 #\a) 5))))
       (test-assert "a non-base32 hash is refused"
         (refused? (list (list "a" 'regular (make-string 52 #\e) 5))))
       (test-assert "a negative size is refused"
         (refused? (list (list "a" 'regular %good-hash -1))))
       (test-assert "nothing written outside after all bad lists"
         (outside-untouched?))
       (test-assert "the destination is still empty"
         (null? (entries dst)))))))

(test-group "string->file-list refuses a malicious serialized list"
  (test-assert "a .. path line yields #f"
    (not (string->file-list
          (string-append %file-list-version "\n../outside/evil regular "
                         %good-hash " 5\n"))))
  (test-assert "a hash with / yields #f"
    (not (string->file-list
          (string-append %file-list-version "\na regular ../../etc/shadow 5\n"))))
  (test-assert "an unknown type yields #f"
    (not (string->file-list
          (string-append %file-list-version "\na fifo " %good-hash " 5\n"))))
  (test-assert "a good list still parses"
    (valid-file-list?
     (string->file-list
      (string-append %file-list-version "\na regular " %good-hash " 5\n")))))

(test-group "a symlink followed by a file beneath it is refused"
  (call-with-temporary-directory
   (lambda (root)
     (let ((dst (string-append root "/dst"))
           (outside (string-append root "/outside"))
           (links (string-append root "/links")))
       (mkdir dst) (mkdir outside) (mkdir links)
       (call-with-output-file (string-append outside "/marker")
         (lambda (p) (display "OUTSIDE-MARKER" p)))
       ;; A symlink entry "a" -> outside, then a regular file "a/evil" beneath
       ;; it.  The list is valid per-entry, but assembly must refuse to write
       ;; through the symlink: ensure-parents lstats "a" and finds a symlink.
       (let ((files (list (list "a" 'symlink %good-hash 7 outside)
                          (list "a/evil" 'regular %good-hash 5))))
         (test-assert "assembly refuses to write through a symlink parent"
           (catch #t
             (lambda ()
               (assemble-file-tree
                files dst
                (lambda (entry)
                  (open-input-file (string-append outside "/marker")))
                #:links-dir links)
               #f)
             (lambda (k . a) #t)))
         (test-assert "nothing written outside through the symlink"
           (and (string=? "OUTSIDE-MARKER"
                          (read-all (string-append outside "/marker")))
                (equal? '("marker")
                        (scandir outside
                                 (lambda (e) (not (member e '("." "..")))))))))))))

(test-group "symlinks and names with spaces round-trip and assemble"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src"))
           (dst (string-append root "/dst"))
           (links (string-append root "/links")))
       (mkdir src) (mkdir dst) (mkdir links)
       ;; A regular file whose name contains a space, and a symlink to it.
       (call-with-output-file (string-append src "/a file")
         (lambda (p) (display "SPACE-CONTENT" p)))
       (symlink "a file" (string-append src "/link"))
       (let* ((files (store-item-files src))
              (serialized (file-list->string files))
              (parsed (string->file-list serialized)))
         (test-assert "the list round-trips with a space name and a symlink"
           (equal? files parsed))
         (test-assert "the symlink entry carries its target"
           (let ((sym (find (lambda (e) (eq? 'symlink (cadr e))) parsed)))
             (and sym (string=? "a file" (list-ref sym 4)))))
         (test-assert "the serialized path is percent-encoded (no raw space)"
           (not (string-contains serialized "a file")))
         ;; Assemble: the symlink is made from the carried target, the space
         ;; name file is fetched.
         (let ((n (assemble-file-tree
                   parsed dst
                   (lambda (entry)
                     (open-input-file
                      (string-append src "/" (car entry))))
                   #:links-dir links)))
           (test-equal "only the regular file is fetched (symlink not fetched)"
             1 n)
           (test-assert "the space-name file is assembled"
             (string=? "SPACE-CONTENT"
                       (read-all (string-append dst "/a file"))))
           (test-assert "the symlink is assembled with its target"
             (and (eq? 'symlink (stat:type (lstat (string-append dst "/link"))))
                  (string=? "a file"
                            (readlink (string-append dst "/link")))))))))))

(test-group "a single-file item assembles when the root does not exist yet"
  ;; The substituter passes a fresh <temp>/restored path that does not exist.
  ;; A single-file item's root IS the file: it must be created fresh, not
  ;; pre-created as a directory (which made O_EXCL fail with EEXIST).
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src-file"))
           (dst (string-append root "/fresh-destination")))
       (call-with-output-file src (lambda (p) (display "SINGLE" p)))
       (let* ((files (store-item-files src))
              (n (assemble-file-tree
                  files dst
                  (lambda (entry) (open-input-file src)))))
         (test-equal "the single file is fetched" 1 n)
         (test-assert "the destination is a regular file with the content"
           (and (eq? 'regular (stat:type (lstat dst)))
                (string=? "SINGLE" (read-all dst)))))))))

;;; Empty directories.  A directory that holds something is implied by the
;;; paths beneath it; an empty one is not, so the list must name it, or the
;;; assembled tree lacks it and its NAR hash is not the item's (or, for an item
;;; that has nothing but empty directories, nothing is assembled at all).

(define (nar-hash file)
  "The nix-base32 NAR hash of FILE, as the substituter checks it."
  (bytevector->nix-base32-string
   (file-hash* file #:recursive? #t #:select? (const #t))))

(define (directory-entries files)
  (filter-map (match-lambda
                ((path 'directory hash size) path)
                (_ #f))
              files))

(define (assemble-as-client files src dst)
  "Assemble DST from FILES the way the substituter does: from the serialized
list, into a destination that does not exist yet, fetching file contents from
SRC."
  (assemble-file-tree (string->file-list (file-list->string files)) dst
                      (lambda (entry)
                        (open-input-file
                         (if (string-null? (car entry))
                             src
                             (string-append src "/" (car entry)))))))

(define (check-empty-directories src expected)
  "Check that the list of SRC names exactly the directories EXPECTED, that each
of them carries the NAR hash of an empty directory and size 0, and that the
tree assembled from the list has SRC's NAR hash."
  (call-with-temporary-directory
   (lambda (scratch)
     (let ((files (store-item-files src))
           (empty (string-append scratch "/empty"))
           (dst (string-append scratch "/restored")))
       (mkdir empty)
       (test-equal "the empty directories are listed"
         expected (directory-entries files))
       (test-assert "a directory entry has the NAR hash of an empty directory, size 0"
         (every (match-lambda
                  ((path 'directory hash size)
                   (and (string=? hash (nar-hash empty)) (= size 0)))
                  (_ #t))
                files))
       (test-equal "the list round-trips through its serialized form"
         files (string->file-list (file-list->string files)))
       (test-assert "the tree assembles"
         (begin (assemble-as-client files src dst) #t))
       (test-equal "the assembled tree has the item's NAR hash"
         (nar-hash src) (nar-hash dst))))))

(test-group "an empty directory inside a tree is listed and assembled"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src")))
       (mkdir src)
       (make-tree src '(("a" . "alpha") ("sub/b" . "beta")))
       (mkdir (string-append src "/empty"))
       (mkdir (string-append src "/sub/also-empty"))
       (check-empty-directories src '("empty" "sub/also-empty"))))))

(test-group "nested empty directories are listed and assembled"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src")))
       (mkdir src)
       (make-tree src '(("f" . "file")))
       ;; x and x/y hold only a directory: only the innermost one is empty.
       (mkdir-p (string-append src "/x/y/z"))
       (mkdir-p (string-append src "/p/q1"))
       (mkdir-p (string-append src "/p/q2"))
       (check-empty-directories src '("p/q1" "p/q2" "x/y/z"))))))

(test-group "an item that is an empty directory is listed and assembled"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src")))
       (mkdir src)
       ;; The root itself is the one entry, with the empty path.
       (check-empty-directories src '(""))))))

(test-group "an item of only empty directories is listed and assembled"
  (call-with-temporary-directory
   (lambda (root)
     (let ((src (string-append root "/src")))
       (mkdir src)
       (mkdir-p (string-append src "/a"))
       (mkdir-p (string-append src "/b/c"))
       (check-empty-directories src '("a" "b/c"))))))

;;; The request for one file.  The publisher splits the request path at '/'
;;; and percent-decodes each component (split-and-decode-uri-path, through
;;; request-path-components in publish.scm), so the client must encode each
;;; component: a raw '#' or '?' ends the path, a literal "%3f" is decoded to
;;; "?", a raw space was refused by a relay in front of the publisher, and a
;;; character beyond Latin-1 cannot go into the request line raw.

(define %uri-path-characters
  ;; What a request path may hold raw (RFC 3986 pchar, '/' and '%').
  (char-set-union (char-set-intersection char-set:ascii char-set:letter+digit)
                  (string->char-set "-._~!$&'()*+,;=:@/%")))

(test-group "a file's request names it exactly"
  (for-each
   (lambda (path)
     (test-equal (string-append "decodes back to the name: " path)
       `("prefix" "goonix" "file" "abc-c++-item" ,@(string-split path #\/))
       (split-and-decode-uri-path
        (uri-path (file-request-uri "http://cache.example:8080/prefix"
                                    "abc-c++-item" path))))
     (test-assert (string-append "only URI characters, no query or fragment: "
                                 path)
       (let ((uri (file-request-uri "http://cache.example:8080/prefix/"
                                    "abc-c++-item" path)))
         (and (not (uri-query uri))
              (not (uri-fragment uri))
              (string-every %uri-path-characters (uri-path uri))))))
   '("with space" "hash#mark" "lit%3fq" "café"
     "Főtanúsítvány.pem" "c++" "sub dir/x?y=1" "a/b/c"))
  (test-equal "a single-file item's request is the item itself"
    '("prefix" "goonix" "file" "abc-c++-item")
    (split-and-decode-uri-path
     (uri-path (file-request-uri "http://cache.example:8080/prefix"
                                 "abc-c++-item" "")))))

;;; The hash of a symlink entry is made from its target alone, without making
;;; a file.  It must be the hash of the NAR that write-file gives for a real
;;; symlink with that target, whatever the target, and listing an item must
;;; make nothing on the side.

(define (write-file-nar-hash file)
  "The nix-base32 sha256 of the NAR that write-file gives for FILE."
  (bytevector->nix-base32-string
   (sha256 (call-with-values open-bytevector-output-port
             (lambda (port get-bytevector)
               (write-file file port)
               (get-bytevector))))))

(define (call-with-utf-8-locale thunk)
  ;; File names outside ASCII need a UTF-8 locale to be made.
  (let ((locale (setlocale LC_ALL)))
    (dynamic-wind
      (lambda () (false-if-exception (setlocale LC_ALL "C.UTF-8")))
      thunk
      (lambda () (setlocale LC_ALL locale)))))

(define %symlink-targets
  ;; Short ones around the eight-byte padding of the NAR strings, a long
  ;; one, one outside ASCII, one with spaces, an absolute and a relative one.
  (list "a" "1234567" "12345678" "123456789"
        (string-append "../" (string-join (make-list 300 "abc") "/"))
        "café/Főtanúsítvány.pem"
        "a target with spaces"
        "/gnu/store/00000000000000000000000000000000-x/bin/sh"
        "../lib/libfoo.so.1"))

(test-group "a symlink's hash is the NAR hash of a real symlink"
  (call-with-utf-8-locale
   (lambda ()
     (call-with-temporary-directory
      (lambda (root)
        (let ((item (string-append root "/item"))
              (names (map (lambda (i) (format #f "l~a" i))
                          (iota (length %symlink-targets)))))
          (mkdir item)
          (for-each (lambda (name target)
                      (symlink target (string-append item "/" name)))
                    names %symlink-targets)
          (let ((files (store-item-files item)))
            (for-each
             (lambda (name target)
               (let ((label (if (> (string-length target) 40)
                                (string-append (string-take target 40) "...")
                                target)))
                 (test-equal (string-append "the hash of write-file's NAR: "
                                            label)
                   (write-file-nar-hash (string-append item "/" name))
                   (match (assoc name files)
                     ((_ 'symlink hash size carried) hash)
                     (entry entry)))
                 (test-equal (string-append "the target is carried: " label)
                   target
                   (match (assoc name files)
                     ((_ 'symlink hash size carried) carried)
                     (entry entry)))))
             names %symlink-targets))
          ;; A single-symlink item: its root is the symlink.
          (let ((link (string-append root "/single")))
            (symlink "../lib/libfoo.so.1" link)
            (test-equal "a symlink item: the hash of write-file's NAR"
              (write-file-nar-hash link)
              (match (store-item-files link)
                ((("" 'symlink hash size target)) hash)
                (files files))))))))))

(test-group "listing an item makes nothing in the temporary directory"
  (call-with-temporary-directory
   (lambda (root)
     (let ((item (string-append root "/item"))
           (made '()))
       (mkdir item)
       (make-tree item '(("f" . "file") ("sub/g" . "file")))
       (mkdir (string-append item "/empty"))
       (symlink "f" (string-append item "/l"))
       (symlink "../f" (string-append item "/sub/l"))
       ;; Record what the listing would make, and let it make it.
       (define (recording procedure)
         (lambda (name . rest)
           (set! made (cons name made))
           (apply procedure name rest)))
       (mock ((guile) mkdtemp (recording mkdtemp))
             (mock ((guile) mkdir (recording mkdir))
                   (mock ((guile) symlink (recording symlink))
                         (store-item-files item))))
       (test-equal "no directory or symlink is made while listing"
         '() made)))))

(test-end "ca-files")