;;; goonix: file-level sharing — list, hash and assemble a store item's files.
;;; GNU Guix --- Functional package management for GNU
;;; Copyright © 2026 goonix contributors
;;;
;;; This file is part of GNU Guix.
;;;
;;; GNU Guix is free software: you can redistribute it and/or modify it
;;; under the terms of the GNU General Public License as published by
;;; the Free Software Foundation, either version 3 of the License, or
;;; (at your option) any later version.

(define-module (guix ca files)
  #:use-module (guix hash)
  #:use-module ((gcrypt hash) #:select (sha256))
  #:use-module ((guix base32) #:select (%nix-base32-charset
                                         bytevector->nix-base32-string))
  #:use-module (guix serialization)
  #:use-module (guix store)
  #:use-module (guix narinfo)
  #:use-module ((guix http-client)
                #:select (http-fetch http-get-error? network-error?))
  #:use-module (guix diagnostics)
  #:use-module ((guix store deduplication)
                #:select (deduplicate nar-sha256))
  #:use-module ((guix build utils) #:select (mkdir-p delete-file-recursively))
  #:use-module ((guix cache) #:select (delete-file* file-expiration-time
                                       maybe-remove-expired-cache-entries))
  #:use-module ((guix workers) #:select (make-pool eventually))
  #:autoload   (guix build syscalls) (fdatasync)
  #:use-module ((ice-9 threads) #:select (make-mutex with-mutex))
  #:use-module ((web uri) #:select (uri-encode uri-decode string->uri
                                    encode-and-join-uri-path))
  #:use-module (web response)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 match)
  #:use-module (rnrs bytevectors)
  #:use-module (rnrs io ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:use-module (srfi srfi-34)
  #:export (store-item-files
            file-list->string
            string->file-list
            valid-file-list?
            links-path
            file-in-links?
            assemble-file-tree
            render-file-list
            %file-list-cache
            render-file
            safe-item-file
            substitute-files
            substitute-files/nar
            file-request-uri
            %file-list-version))

;;; Commentary:
;;;
;;; File-level substitution (plan section 9.1): the server lists the file
;;; hashes of an item; the client fetches only files it does not already have
;;; in /gnu/store/.links.  The hash of a file is the NAR serialisation hash
;;; (hashPath in nix/libstore/optimise-store.cc), which includes the execute
;;; bit; file-hash* with #:recursive? #t computes the same hash, and the
;;; .links entry is .links/<nix-base32-hash>.
;;;
;;; A file list is a list of entries (RELATIVE-PATH TYPE HASH SIZE), where
;;; RELATIVE-PATH is relative to the item root ("" for a single-file item),
;;; TYPE is regular or executable, HASH is the nix-base32 NAR hash and SIZE is
;;; the byte size.  A symlink entry has a fifth field, its TARGET string, and
;;; HASH is the NAR hash of the symlink (its target's NAR form); the assembler
;;; makes the symlink from the carried target without following it.
;;; A directory that holds anything is implied by the paths beneath it and is
;;; not listed.  An empty directory has no path beneath it, so it is listed
;;; with TYPE directory, HASH the NAR hash of the directory (the same for every
;;; empty directory) and SIZE 0; the root of an item that is itself an empty
;;; directory is the entry with the empty path.
;;;
;;; The serialized form (version goonix-files-2) percent-encodes paths and
;;; symlink targets, so a name with a space or newline cannot break the line
;;; format; a line that does not parse invalidates the whole list.  A file is
;;; fetched from /goonix/file/NAME/PATH with each component of NAME and PATH
;;; percent-encoded, so its name reaches the server as it is.  The list
;;; comes from an untrusted cache: every entry is validated before the first
;;; write, and any failure of the file-level path falls back to the NAR (the
;;; substituter's NarHash check is unchanged).
;;;
;;; Code:

(define %file-list-version "goonix-files-2")

;; Paths and symlink targets are percent-encoded in the serialized list so a
;; name with a space or newline cannot break the line format or vanish.  The
;; encoding cannot contain whitespace or newlines (uri-encode escapes them).
(define (encode-path path)
  (if (string-null? path) "." (uri-encode path)))

(define (decode-path token)
  (if (string=? token ".") "" (uri-decode token)))

(define (file-nar-hash file)
  "Return the nix-base32 NAR hash of FILE, the hash .links keys on."
  (bytevector->nix-base32-string (file-hash* file #:recursive? #t)))

(define (symlink-nar-hash target)
  "Return the nix-base32 NAR hash of a symlink whose target is TARGET."
  ;; The NAR of a symlink is fixed framing around its target, so it is
  ;; written here in memory, with write-string as write-file writes it: the
  ;; publisher lists an item on request, and listing makes no file.
  (bytevector->nix-base32-string
   (sha256
    (call-with-values open-bytevector-output-port
      (lambda (port get-bytevector)
        (for-each (lambda (string) (write-string string port))
                  (list "nix-archive-1" "(" "type" "symlink" "target" target ")"))
        (get-bytevector))))))

(define (store-item-files root)
  "Return the file list of the store item at ROOT: a list of (RELATIVE-PATH
TYPE HASH SIZE) entries, sorted by path.  ROOT may be a directory or a single
regular file / symlink.  An empty directory, ROOT included, is an entry of
its own."
  (define (walk file relative)
    (let ((stat (lstat file)))
      (case (stat:type stat)
        ((directory)
         (match (sort (scandir file (lambda (e) (not (member e '("." "..")))))
                      string<?)
           (()
            ;; Nothing beneath it implies this directory: without an entry
            ;; the assembled tree would lack it and its NAR hash would not be
            ;; the item's.
            (list (list relative 'directory (file-nar-hash file) 0)))
           (entries
            (append-map
             (lambda (entry)
               (walk (string-append file "/" entry)
                     (if (string-null? relative)
                         entry
                         (string-append relative "/" entry))))
             entries))))
        ((regular)
         (let ((exec? (logand (stat:mode stat) #o111)))
           (list (list relative
                       (if (zero? exec?) 'regular 'executable)
                       (file-nar-hash file)
                       (stat:size stat)))))
        ((symlink)
         (let ((target (readlink file)))
           (list (list relative 'symlink
                       (symlink-nar-hash target)
                       (string-length target)
                       target))))
        (else '()))))
  (walk root ""))

(define (file-list->string files)
  "Serialize FILES, a file list, to a string (one entry per line).  Paths and
symlink targets are percent-encoded so they cannot contain whitespace or
newlines.  A symlink entry carries its target as a fifth field."
  (call-with-output-string
    (lambda (port)
      (format port "~a~%" %file-list-version)
      (for-each (match-lambda
                  ((path type hash size)
                   (format port "~a ~a ~a ~a~%"
                           (encode-path path) type hash size))
                  ((path 'symlink hash size target)
                   (format port "~a symlink ~a ~a ~a~%"
                           (encode-path path) hash size
                           (uri-encode target))))
                files))))

(define (valid-file-entry? entry)
  "Whether ENTRY is a well-formed file-list entry: a path whose components are
non-empty and not \".\" or \"..\" (or the empty path for a single-file item), a
known type, a nix-base32 sha256 hash of exactly 52 characters, and a
non-negative integer size.  A symlink entry carries a target string as a fifth
field.  A cache is untrusted: any entry failing this can name a path outside
the destination or a .links file outside the store, so the whole list is
refused."
  (define (good-path? path)
    (and (string? path)
         (or (string-null? path)
             (every (lambda (c)
                      (and (not (string-null? c))
                           (not (string=? c "."))
                           (not (string=? c ".."))))
                    (string-split path #\/)))))
  (define (good-hash? hash)
    (and (string? hash)
         (= 52 (string-length hash))
         (string-every %nix-base32-charset hash)))
  (define (good-size? size)
    (and (integer? size) (>= size 0)))
  (match entry
    ((path type hash size)
     (and (good-path? path)
          (memq type '(regular executable directory))
          (good-hash? hash)
          (good-size? size)))
    ((path 'symlink hash size target)
     (and (good-path? path)
          (good-hash? hash)
          (good-size? size)
          (string? target)))
    (_ #f)))

(define (valid-file-list? files)
  "Whether FILES is a list of well-formed entries (see valid-file-entry?)."
  (and (list? files)
       (every valid-file-entry? files)))

(define (string->file-list str)
  "Parse STR, a serialized file list, back to a list of entries.  Paths and
symlink targets are percent-decoded.  A list with any malformed entry is
refused whole (returns #f), so the substituter falls back to the NAR rather
than trusting a malicious cache's paths or hashes.  A line that does not parse
makes the whole list invalid, never silently dropped."
  (let ((lines (string-split str #\newline)))
    (match lines
      ((version rest ...)
       (and (string=? version %file-list-version)
            (let ((entries
                   (filter-map
                    (lambda (line)
                      (and (not (string-null? line))
                           (match (string-tokenize line)
                             ((path type hash size)
                              (list (decode-path path)
                                    (string->symbol type)
                                    hash
                                    (string->number size)))
                             ((path "symlink" hash size target)
                              (list (decode-path path) 'symlink
                                    hash
                                    (string->number size)
                                    (uri-decode target)))
                             (_ #f))))
                    rest)))
              ;; Every non-empty line must parse to a valid entry; a line that
              ;; does not parse, or an entry that fails validation, refuses the
              ;; whole list.
              (and (= (length entries)
                      (count (lambda (l) (not (string-null? l))) rest))
                   (valid-file-list? entries)
                   entries))))
      (_ #f))))

(define (links-path store hash)
  "Return the .links path for HASH in STORE's store directory."
  (string-append (%store-prefix) "/.links/" hash))

(define (file-in-links? store hash)
  "Whether STORE's .links already has a file with the nix-base32 NAR hash HASH."
  (file-exists? (links-path store hash)))

(define* (assemble-file-tree files root fetch-file #:key (links-dir #f))
  "Assemble the file tree described by FILES under ROOT.  FETCH-FILE is called
as (FETCH-FILE ENTRY) and returns an input port with the file's content (or,
for a symlink, its target string); it is called only for files whose hash is
not already in LINKS-DIR (when given), which are hard-linked instead.  Returns
the number of files fetched.

FILES is untrusted (it comes from a cache).  Every entry is validated first
and the whole list refused if any is bad.  The tree is built without following
symlinks: each parent directory is created with mkdir and checked with lstat to
be a real directory inside ROOT, an entry whose parent is a symlink is refused,
files are created fresh with O_NOFOLLOW|O_EXCL, and a .links entry is linked
only when it is a regular file.  Nothing is written or chmodded outside ROOT."
  (define fetched 0)

  (define (links-file hash)
    ;; HASH is validated (52 nix-base32 chars), so this cannot escape .links.
    (string-append links-dir "/" hash))

  (define (have-links? hash)
    (and links-dir
         (let ((lf (links-file hash)))
           (and (file-exists? lf)
                (eq? 'regular (stat:type (lstat lf)))))))

  (define (link-from-links hash dest)
    ;; Hard-link from .links; fall back to a copy on a different filesystem.
    ;; The .links entry is already read-only; its mode is left alone.
    (catch 'system-error
      (lambda () (link (links-file hash) dest))
      (lambda args
        (if (= EXDEV (system-error-errno args))
            (copy-file (links-file hash) dest)
            (apply throw args)))))

  (define (ensure-parents path)
    ;; Create each parent directory of PATH (relative to ROOT) with mkdir and
    ;; verify with lstat that it is a real directory inside ROOT.  Refuse if
    ;; any component is a symlink or a non-directory.
    (let loop ((dir root) (components (string-split path #\/)))
      (match components
        ((or () (_)) #t)                    ;no parent to create for the leaf
        ((next . more)
         (let ((sub (string-append dir "/" next)))
           (if (file-exists? sub)
               (unless (eq? 'directory (stat:type (lstat sub)))
                 (error "parent is not a real directory" sub))
               (begin (mkdir sub) (chmod sub #o755)))
           (loop sub more))))))

  (define (copy-in input output)
    (let loop ()
      (let ((bv (get-bytevector-n input 65536)))
        (unless (eof-object? bv)
          (put-bytevector output bv)
          (loop)))))

  (define (write-regular entry dest type)
    ;; Create DEST fresh with O_NOFOLLOW|O_EXCL so a symlink at DEST is never
    ;; followed and an existing file is never clobbered.  FETCH-FILE returns an
    ;; input port with the content.  chmod the file we created, never a path
    ;; that could resolve outside ROOT.
    (let ((out (open dest (logior O_WRONLY O_CREAT O_EXCL O_NOFOLLOW) #o600))
          (in (fetch-file entry)))
      (dynamic-wind
        (const #t)
        (lambda () (copy-in in out))
        (lambda () (close-port out) (close-port in))))
    (set! fetched (+ fetched 1))
    (chmod dest (if (eq? type 'executable) #o555 #o444)))

  (define (assemble-entry entry)
    (match entry
      ((path 'symlink hash size target)
       ;; The target is carried in the (validated) list; make the symlink with
       ;; it, never following it.  No fetch needed.
       (let ((dest (if (string-null? path) root (string-append root "/" path))))
         (unless (string-null? path)
           (ensure-parents path))
         (symlink target dest)))
      ((path type hash size)
       (let ((dest (if (string-null? path) root (string-append root "/" path))))
         (unless (string-null? path)
           (ensure-parents path))
         (case type
           ((directory)
            (unless (file-exists? dest)
              (mkdir dest)
              (chmod dest #o755)))
           ((regular executable)
            (if (have-links? hash)
                (link-from-links hash dest)
                (write-regular entry dest type))))))))

  ;; Validate the whole untrusted list before the first write.
  (unless (valid-file-list? files)
    (error "invalid file list" files))
  ;; The destination root itself may not exist yet (the substituter passes a
  ;; fresh <temp>/restored path).  Create it as a directory only when the list
  ;; describes a tree (some entry has a non-empty path); a single-file item's
  ;; root IS the file, created fresh by write-regular below.
  (when (and (not (file-exists? root))
             (any (lambda (e) (not (string-null? (car e)))) files))
    (mkdir root)
    (chmod root #o755))
  ;; Deepest paths last so parents exist; sort by depth then name.
  (for-each assemble-entry
            (sort files
                  (lambda (a b)
                    (let ((da (string-count (car a) #\/))
                          (db (string-count (car b) #\/)))
                      (if (= da db)
                          (string<? (car a) (car b))
                          (< da db))))))
  fetched)

;;; Lists kept on disk.  A store item does not change while it is registered,
;;; so its list is made once and kept, and used while the item is the one it
;;; was made for: under the publisher's --cache directory, or, without --cache,
;;; under the directory named by GOONIX_FILE_LIST_CACHE (lists only; the
;;; publisher still makes NARs on the fly).  A worker makes the list, never
;;; the request: walking a large item in the request would hold the
;;; publisher's one request thread, and every other answer with it.  Until the
;;; list is there, the request gets a 404 marked X-Baking, and the client
;;; falls back to the NAR.  A list is removed once its item has left the
;;; store, TTL (%default-file-list-ttl without --ttl) after its last use: the
;;; files of a list can only be served while the item is in the store.

(define %file-list-cache
  ;; The directory of lists of a publisher without --cache, or #f.
  (make-parameter (getenv "GOONIX_FILE_LIST_CACHE")))

(define %baking-file-list-ttl
  ;; Seconds a client or relay may keep the 404 of a list not made yet.
  60)

(define %default-file-list-ttl
  ;; Seconds after its last use that the list of a vanished item stays,
  ;; without --ttl.
  (* 24 3600))

(define (file-list-directory cache)
  "The directory of kept lists, given the publisher's CACHE directory (or #f),
or #f when lists are made for each request."
  (if cache
      (string-append cache "/goonix-files")
      (%file-list-cache)))

(define (item-base-name? name)
  "Whether NAME has the form of the base name of a store item, so that it names
a file directly inside the directory of lists."
  (and (> (string-length name) 33)
       (char=? #\- (string-ref name 32))
       (string-every %nix-base32-charset (string-take name 32))
       (not (string-index name #\/))))

(define (kept-file-lists directory)
  "The files of DIRECTORY that hold lists (not the temporary ones)."
  (map (lambda (name) (string-append directory "/" name))
       (or (scandir directory item-base-name?) '())))

(define (file-list-expiration ttl)
  "Return the expiration time of a kept list, as maybe-remove-expired-cache-entries
wants it: never while its item is in the store, else TTL after its last use."
  (let ((expiration (file-expiration-time ttl)))
    (lambda (file)
      (if (file-exists? (string-append (%store-prefix) "/" (basename file)))
          +inf.0
          (expiration file)))))

(define (write-file-list directory item)
  "Write the list of ITEM to DIRECTORY: to a temporary file, renamed into
place, so that a list is served whole or not at all.  If making the list
fails (the item vanished, the disk is full), the temporary file is removed:
expiry only looks at kept lists."
  (let* ((template (string-append directory "/.tmp-" (basename item) "-XXXXXX"))
         (port (mkstemp! template))
         (kept? #f))
    (dynamic-wind
      (const #t)
      (lambda ()
        (display (file-list->string (store-item-files item)) port)
        (chmod port (logand #o644 (lognot (umask))))
        (force-output port)
        (fdatasync port)
        (close-port port)
        (rename-file template (string-append directory "/" (basename item)))
        (set! kept? #t))
      (lambda ()
        (close-port port)
        (unless kept?
          (delete-file* template))))))

(define (bake-file-list directory item ttl)
  "Make and keep the list of ITEM in DIRECTORY unless it is there, then remove
the expired lists."
  (let ((ttl (or ttl %default-file-list-ttl)))
    (mkdir-p directory)
    (unless (file-exists? (string-append directory "/" (basename item)))
      (write-file-list directory item))
    (maybe-remove-expired-cache-entries directory kept-file-lists
                                        #:entry-expiration
                                        (file-list-expiration ttl)
                                        #:cleanup-period ttl)))

(define %file-list-pool
  ;; The worker of a publisher without --cache, which has no pool of its own.
  (delay (make-pool 1 #:thread-name "publish file lists")))

(define %baking-file-lists
  ;; Items whose list a worker is making or is about to make.
  (make-hash-table))

(define %baking-file-lists-mutex
  (make-mutex))

(define (schedule-file-list pool directory item ttl)
  "Have a worker of POOL make the list of ITEM, unless one is at it already."
  (when (with-mutex %baking-file-lists-mutex
          (and (not (hash-ref %baking-file-lists item))
               (begin
                 (hash-set! %baking-file-lists item #t)
                 #t)))
    (eventually pool
      (dynamic-wind
        (const #t)
        (lambda ()
          (bake-file-list directory item ttl))
        (lambda ()
          (with-mutex %baking-file-lists-mutex
            (hash-remove! %baking-file-lists item)))))))

(define* (render-file-list store request name #:key cache pool ttl)
  "Render the file list of the store item named NAME (a base name) as a
text/plain response, for file-level substitution.  Returns two values: the
response headers and the body (a string, or #f for a kept list, which the
server sends from its file).  A missing item gives a 404.

When lists are kept (CACHE, the publisher's --cache directory, or
GOONIX_FILE_LIST_CACHE), a kept list made for the item as it is registered
now is served from disk; otherwise a worker of POOL (of its own without
--cache) makes it and the request gets a 404 marked X-Baking.  TTL is the publisher's --ttl, for Cache-Control and expiry.
Without kept lists, the list is made for each request."
  (define item
    (string-append (%store-prefix) "/" name))

  (define (not-found)
    (values (build-response #:code 404) "not found"))

  (define (make-it directory)
    (schedule-file-list (or pool (force %file-list-pool)) directory item ttl)
    (values (build-response
             #:code 404
             #:headers `((cache-control (max-age . ,%baking-file-list-ttl))
                         (x-baking . "1")))
            "Making the file list.\n"))

  (match (file-list-directory cache)
    (#f
     (if (valid-path? store item)
         (values '((content-type . (text/plain (charset . "UTF-8"))))
                 (file-list->string (store-item-files item)))
         (not-found)))
    (directory
     (let ((file (string-append directory "/" name)))
       (cond ((not (item-base-name? name))
              (not-found))
             ((stat file #f)
              =>
              (lambda (stat)
                ;; A kept list is for the item registered when it was made.
                ;; An item of that name can be collected and built again
                ;; with other content (a build that is not reproducible):
                ;; a list older than the registration describes the old one,
                ;; so it is made again.  Its mtime is when it was written
                ;; (only its atime is marked below); the same second counts
                ;; as current.
                (match (guard (c ((store-protocol-error? c) #f))
                         (query-path-info store item))
                  (#f
                   (not-found))
                  (info
                   (if (>= (stat:mtime stat) (path-info-registration-time info))
                       (begin
                         ;; Mark the use, as for a kept narinfo, for expiry.
                         (utime file (current-time) (stat:mtime stat) 0 0)
                         (values `((content-type
                                    . (text/plain (charset . "UTF-8")))
                                   ,@(if ttl
                                         `((cache-control (max-age . ,ttl)))
                                         '())
                                   (x-raw-file . ,file))
                                 #f))
                       (begin
                         (delete-file* file)
                         (make-it directory)))))))
             ((valid-path? store item)
              (make-it directory))
             (else
              (not-found)))))))

(define (safe-item-file item path)
  "Resolve PATH (relative, slash-separated) under the store item directory
ITEM, returning the absolute file name only when it is a regular file safely
inside ITEM, else #f.  ITEM itself must be a real directory: a store item can
be a symlink with any target (a builder may write (symlink \"/etc\" out)), and
walking through it would serve files outside the store.  Rejects empty, \".\"
and \"..\" components, and refuses a symlink anywhere along the path (a
mid-path symlink could lead out of the item, and upstream's NAR serving never
follows one).  Each component is checked with lstat so the final component's
type is not the only guard."
  (and (not (string-null? path))
       (file-exists? item)
       (eq? 'directory (stat:type (lstat item)))
       (let ((components (string-split path #\/)))
         (and (every (lambda (c)
                       (and (not (string-null? c))
                            (not (string=? c "."))
                            (not (string=? c ".."))))
                     components)
              (let loop ((dir item) (rest components))
                (match rest
                  (() #f)
                  ((last)
                   (let ((file (string-append dir "/" last)))
                     (and (file-exists? file)
                          (eq? 'regular (stat:type (lstat file)))
                          file)))
                  ((next . more)
                   (let ((sub (string-append dir "/" next)))
                     ;; The intermediate component must be a real directory,
                     ;; not a symlink (which could point outside the item).
                     (and (file-exists? sub)
                          (eq? 'directory (stat:type (lstat sub)))
                          (loop sub more))))))))))

(define (render-file store request name path)
  "Render the raw bytes of one file (PATH, relative) of the store item NAME.
An empty PATH serves the item itself when it is a single regular file (the
file list of a single-file item has one entry with the empty path).  Returns
two values: the response headers (with x-raw-file for the web server) and #f.
A missing item or file, or a path that escapes the item, gives a 404."
  (define (not-found)
    (values (build-response #:code 404) "not found"))
  (let* ((item (string-append (%store-prefix) "/" name))
         (file (and (valid-path? store item)
                    (if (string-null? path)
                        ;; The item itself, only when it IS a regular file.
                        (and (file-exists? item)
                             (eq? 'regular (stat:type (lstat item)))
                             item)
                        (safe-item-file item path)))))
    ;; Second guard: the canonical (symlink-resolved) file must stay inside the
    ;; canonical item (or be the single-file item itself).  safe-item-file
    ;; already refuses a symlink on any component; this catches anything that
    ;; slips through.
    (if (and file
             (let ((canon-item (canonicalize-path item))
                   (canon-file (canonicalize-path file)))
               (or (string=? canon-file canon-item)
                   (string-prefix? (string-append canon-item "/") canon-file))))
        (values `((content-type . (application/octet-stream
                                   (charset . "ISO-8859-1")))
                  (x-raw-file . ,file))
                #f)
        (not-found))))

(define (cache-uri cache-url . components)
  "Return the URI of COMPONENTS, strings, under CACHE-URL.  Each component is
percent-encoded on its own, as the publisher decodes each on its own
(split-and-decode-uri-path in publish.scm): a name with a space, '#', '?', a
literal '%' or a character outside ASCII reaches the server as it is, and the
request line holds only URI characters, as a relay in front of the publisher
may require."
  (string->uri (string-append (if (string-suffix? "/" cache-url)
                                  cache-url
                                  (string-append cache-url "/"))
                              (encode-and-join-uri-path components))))

(define (file-request-uri cache-url name path)
  "Return the URI of the file at PATH, a relative path from a validated file
list, of the store item NAME under CACHE-URL.  The empty PATH of a single-file
item gives the item's own URI, without a trailing slash."
  (apply cache-uri cache-url "goonix" "file" name
         (if (string-null? path) '() (string-split path #\/))))

(define* (substitute-files cache-url name root #:key (links-dir #f) timeout)
  "File-level substitution: fetch the file list of the store item NAME from
the cache at CACHE-URL, then assemble its tree under ROOT, fetching only the
files whose NAR hash is not already in LINKS-DIR (hard-linking the rest).
Returns the number of files fetched over the network."
  (define (fetch-text uri)
    (let-values (((port resp) (http-fetch uri #:timeout timeout)))
      (let ((text (get-string-all port)))
        (close-port port)
        text)))
  (let* ((list-text (fetch-text (cache-uri cache-url "goonix" "files" name)))
         (files (string->file-list list-text)))
    (unless files
      (error "invalid file list from cache" name))
    (assemble-file-tree
     files root
     (lambda (entry)
       (match entry
         ((path type hash size)
          ;; Return an input port with the file's content; assemble-file-tree
          ;; creates the destination safely and copies from it.  (Symlinks
          ;; carry their target in the list and are never fetched.)
          (let-values (((port resp)
                        (http-fetch (file-request-uri cache-url name path)
                                    #:timeout timeout)))
            port))))
     #:links-dir links-dir)))

(define* (substitute-files/nar narinfo destination
                               #:key (links-dir #f) timeout
                               (open-connection-for-uri #f))
  "File-level substitution for the daemon's substituter: an OPTIMISATION over
the NAR.  Fetch the file list of NARINFO's item from its cache, assemble the
tree under DESTINATION (hard-linking files already in LINKS-DIR, fetching the
rest over /goonix/file), and return two values like 'download-nar': the
expected NAR hash from NARINFO and the actual NAR hash of the assembled tree.

Any failure of the file-level path — a parse error, an unsupported entry, an
assembly error, or an actual NAR hash different from the expected one — deletes
DESTINATION and returns (values #f #f), so the caller downloads the NAR, which
its unchanged bytevector=? check then verifies.  File-level fetching must never
make a substitution fail that the NAR path would complete.  A message goes to
stderr so a failing cache is visible."
  (define cache-url (narinfo-uri-base narinfo))
  (define name (basename (narinfo-path narinfo)))
  (define (fetch-text uri)
    (let-values (((port resp) (http-fetch uri #:timeout timeout)))
      (let ((text (get-string-all port)))
        (close-port port)
        text)))
  (define (fallback reason)
    ;; Delete any partial assembly and signal "no file list" so the caller
    ;; downloads the NAR.
    (format (current-error-port)
            "goonix: file-level substitution of '~a' fell back to the NAR: ~a~%"
            name reason)
    (catch 'system-error
      (lambda () (delete-file-recursively destination))
      (const #f))
    (values #f #f))
  ;; Catch ANY failure of the file-level path, not just network errors: an
  ;; unsupported entry, a refused parent, EEXIST, etc. must fall back too.
  (guard (c (#t (fallback (format #f "~s" c))))
    (let* ((list-text (fetch-text (cache-uri cache-url "goonix" "files" name)))
           (files (string->file-list list-text)))
      (if (not files)
          (fallback "invalid file list")
          (begin
            ;; Delete DESTINATION first, as download-nar does.
            (catch 'system-error
              (lambda () (delete-file-recursively destination))
              (const #f))
            (assemble-file-tree
             files destination
             (lambda (entry)
               (match entry
                 ((path type hash size)
                  ;; Return an input port with the file's content;
                  ;; assemble-file-tree creates the destination safely
                  ;; (O_NOFOLLOW|O_EXCL) and copies.  Symlinks carry their
                  ;; target in the list and are not fetched.
                  (let-values (((port resp)
                                (http-fetch (file-request-uri cache-url
                                                              name path)
                                            #:timeout timeout)))
                    port))))
             #:links-dir links-dir)
            ;; The actual NAR hash of the assembled tree, computed the same way
            ;; the daemon's hashPath does (file-hash* recursive writes the NAR
            ;; form).  If it differs from the narinfo's, the cache served wrong
            ;; bytes: fall back to the NAR rather than fail the substitution.
            (let-values (((algorithm expected)
                          (narinfo-hash-algorithm+value narinfo)))
              (let ((actual (file-hash* destination #:algorithm algorithm
                                        #:recursive? #t
                                        #:select? (const #t))))
                (if (bytevector=? actual expected)
                    (begin
                      ;; Deduplicate the assembled files into the store's
                      ;; .links, as the NAR path's dump-file/deduplicate does,
                      ;; so a later item sharing a file hard-links it instead
                      ;; of fetching it again.
                      (when links-dir
                        (for-each (match-lambda
                                    ((path type hash size)
                                     (when (memq type '(regular executable))
                                       (let ((file (if (string-null? path)
                                                       destination
                                                       (string-append destination "/" path))))
                                         (deduplicate file (nar-sha256 file)
                                                      #:store (dirname links-dir)))))
                                    ((path 'symlink hash size target) #f))
                                  files))
                      (values expected actual))
                    (fallback "assembled NAR hash differs from the narinfo")))))))))

;;; files.scm ends here