;; A collection must remove invalid store entries (no database row):
;; partial downloads, failed-build leftovers, crash debris -- and must
;; never remove something in use: a temp-rooted invalid path, the
;; output of a build in progress (and its .lock/.chroot siblings).
;; The .links and trash directories are not entries the sweep
;; considers: the collector deletes the trash directory outright at
;; the end of every collection, and unlinks .links files with no
;; other link, counting both in the bytes freed.
;;
;; This probe runs against BOTH daemons (collector-invalid.sh); the
;; harness compares the printed removed/kept lines, so the expected
;; sets come from the C++ run itself.  The probe asserts only what any
;; correct collector must do: an entry it reports as deleted is gone,
;; a rooted entry survives, a building output survives and the build
;; still completes, and the reported freed figure accounts for the
;; invalid file and directory contents the C++ way (threshold 1 for
;; non-store names, trash contents counted at the end).
;;
;; Scenario A (unbounded): plant invalid entries, collect, compare.
;; Scenario B (bounded): same fixture shape, small min-freed; the
;; sweep runs first (invalid paths are preferred), so with a tiny
;; target the invalid entries still go and valid dead paths stay.
(use-modules ((guix utils) #:select (%current-system))
             (guix store) (guix derivations) (guix tests)
             (gnu packages bootstrap) (ice-9 textual-ports) (ice-9 threads)
             (ice-9 ftw) (srfi srfi-1) (srfi srfi-11) (srfi srfi-34))

(define (assert condition message)
  (unless condition (error message)))

(define fixture (getenv "COL_FIXTURE"))
(define socket (getenv "COL_SOCKET"))
(define store-dir (getenv "NIX_STORE_DIR"))

(define (marker name)
  (call-with-output-file (string-append fixture "/" name)
    (lambda (port) (display "done" port) (newline port))))

(define (wait-marker name)
  (let loop ()
    (unless (file-exists? (string-append fixture "/" name))
      (usleep 10000) (loop))))

(define (store-entry name) (string-append store-dir "/" name))
(define (exists-entry? name) (file-exists? (store-entry name)))
(define (show-kept label names)
  (format #t "~a-kept: ~a~%" label
          (string-join (sort (filter exists-entry? names) string<?) " ")))
(define (show-gone label names)
  (format #t "~a-gone: ~a~%" label
          (string-join (sort (filter (lambda (n) (not (exists-entry? n))) names)
                             string<?) " ")))

(define big-size 16384)
(define payload (make-string big-size #\z))

;; Plant the invalid fixture directly in the store (no database rows):
;; a plain file, a directory tree, a store-shaped file and directory,
;; the .lock/.chroot siblings of a temp-rooted invalid path, and
;; .links/trash content.  The collector deletes the trash directory
;; at the end of a collection and unlinks .links files that have no
;; other link, so that content goes; the directories themselves are
;; not sweep entries.  .links may already exist (the adds above
;; deduplicate), so create it and trash only when absent.
(define (mkdir-when-absent name)
  (unless (file-exists? (store-entry name))
    (mkdir (store-entry name))))
(define (plant!)
  (call-with-output-file (store-entry "junk-file")
    (lambda (p) (display "junk" p)))
  (mkdir (store-entry "junk-tree"))
  (call-with-output-file (store-entry "junk-tree/inner")
    (lambda (p) (display payload p)))
  (call-with-output-file (store-entry "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-junk-store-file")
    (lambda (p) (display payload p)))
  (mkdir (store-entry "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-junk-store-dir"))
  (call-with-output-file (store-entry "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-junk-store-dir/inner")
    (lambda (p) (display "inner" p)))
  (call-with-output-file (store-entry "cccccccccccccccccccccccccccccccc-rooted-invalid")
    (lambda (p) (display "rooted invalid" p)))
  (call-with-output-file (store-entry "cccccccccccccccccccccccccccccccc-rooted-invalid.lock")
    (lambda (p) (display "" p)))
  (mkdir (store-entry "cccccccccccccccccccccccccccccccc-rooted-invalid.chroot"))
  (mkdir-when-absent ".links")
  (call-with-output-file (store-entry ".links/keepme")
    (lambda (p) (display "linked content" p)))
  (mkdir-when-absent "trash")
  (call-with-output-file (store-entry "trash/keepme")
    (lambda (p) (display "trash content" p))))

(define invalid-names
  '("junk-file" "junk-tree"
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-junk-store-file"
    "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-junk-store-dir"))
(define rooted-names
  '("cccccccccccccccccccccccccccccccc-rooted-invalid"
    "cccccccccccccccccccccccccccccccc-rooted-invalid.lock"
    "cccccccccccccccccccccccccccccccc-rooted-invalid.chroot"))
(define keeper-names '(".links" ".links/keepme" "trash" "trash/keepme"))

(%graft? #f)
(define a (open-connection socket))
(set-build-options a #:use-substitutes? #f #:offload? #f)

;; A valid dead path and a valid rooted path ride along, so the sweep's
;; preference order (invalid first) is observable under a bound.
(define dead-valid (add-text-to-store a "col-invalid-dead-valid" "dead valid"))
(define live-valid (add-text-to-store a "col-invalid-live-valid" "live valid"))
(add-permanent-root live-valid)

(plant!)

;; A second connection temp-roots the invalid path (and only it).
(define b (open-connection socket))
(set-build-options b #:use-substitutes? #f)
(add-temp-root b (store-entry "cccccccccccccccccccccccccccccccc-rooted-invalid"))

;; --- Scenario A: unbounded collection.
(let-values (((deleted freed) (collect-garbage a)))
  (assert (member dead-valid deleted) "scenario A: dead valid path not collected")
  (assert (not (member live-valid deleted)) "scenario A: rooted valid path collected")
  (for-each (lambda (p)
              (assert (not (file-exists? p))
                      (string-append "scenario A: reported deleted but present: " p)))
            deleted)
  (assert (exists-entry? "cccccccccccccccccccccccccccccccc-rooted-invalid")
          "scenario A: temp-rooted invalid path was removed")
  (assert (file-exists? live-valid) "scenario A: rooted valid path deleted")
  (show-gone "A-invalid" invalid-names)
  (show-kept "A-rooted" rooted-names)
  (show-kept "A-keepers" keeper-names)
  (format #t "A-freed: ~a~%" freed)
  ;; Cross-check only (the differential is the oracle): junk-file (4,
  ;; threshold 1) + junk-tree/inner (16384, trash at threshold 1) +
  ;; the store-shaped file (16384: deletes in place at threshold 2,
  ;; nlink 1 counts) + the store-shaped dir's inner (5, trash) +
  ;; dead-valid's file (10 bytes, in place at threshold 2, nlink 1) +
  ;; the planted trash content (13 bytes, deleted with the trash
  ;; directory) + the planted .links file (14 bytes, unlinked as an
  ;; unused link).
  (assert (= freed (+ 4 big-size big-size 5 10 13 14))
          (string-append "scenario A cross-check: freed " (number->string freed))))

;; --- Scenario B: bounded collection, tiny target.
;; Plant a fresh invalid file; the sweep runs before valid paths, so
;; with min-freed = 1 the invalid file still goes (counted in the
;; result), and a freshly planted dead valid path stays.
(call-with-output-file (store-entry "junk-bounded")
  (lambda (p) (display "bounded junk" p)))
(define dead-valid-2 (add-text-to-store a "col-invalid-dead-valid-2" "dead valid 2"))
(let-values (((deleted freed) (collect-garbage a 1)))
  (for-each (lambda (p)
              (assert (not (file-exists? p))
                      (string-append "scenario B: reported deleted but present: " p)))
            deleted)
  (show-gone "B-invalid" '("junk-bounded"))
  (format #t "B-freed: ~a~%" freed)
  (format #t "B-dead2-kept: ~a~%"
          (if (file-exists? dead-valid-2) "yes" "no")))

;; --- Scenario C: a build in progress survives a collection.
(let ((shell (add-to-store a "bash" #t "sha256"
               (search-bootstrap-binary "bash" (%current-system)))))
  (define script
    (add-text-to-store a "col-invalid-blocked-builder.sh"
      (string-append
        "printf running > '" fixture "/builder-started'\n"
        "while test ! -e '" fixture "/release-builder'; do\n"
        "  read -t 1 _ < '" fixture "/tick' || true\n"
        "done\n"
        "printf done > \"$out\"\n")))
  (define drv (derivation a "col-invalid-blocked-build" shell (list "-e" script)
                          #:sources (list shell script)))
  (define build-conn (open-connection socket))
  (set-build-options build-conn #:use-substitutes? #f #:offload? #f)
  (define build-thread
    (call-with-new-thread
      (lambda ()
        (guard (c (#t (marker "build-failed")))
          (build-derivations build-conn (list drv))
          (marker "build-done")))))
  (wait-marker "builder-started")
  ;; The output path (invalid until the build registers it) and its
  ;; .lock sibling exist or not depending on the daemon's build order;
  ;; record what is there, collect, then require it all to survive.
  (define output (derivation->output-path drv))
  (define out-name (basename output))
  (define before (filter exists-entry?
                         (list out-name (string-append out-name ".lock")
                               (string-append out-name ".chroot"))))
  (let-values (((deleted freed) (collect-garbage a)))
    (assert (not (member output deleted))
            "scenario C: in-progress output was collected")
    (for-each (lambda (n)
                (assert (exists-entry? n)
                        (string-append "scenario C: in-use entry removed: " n)))
              before)
    (format #t "C-building-kept: ~a~%"
            (string-join
             (sort (map (lambda (name)
                          (string-append "role:"
                            (cond ((string-suffix? ".lock" name) "lock")
                                  ((string-suffix? ".chroot" name) "chroot")
                                  (else "output"))))
                        before)
                   string<?) " "))
    (format #t "C-output-present: ~a~%" (if (member out-name before) "yes" "no")))
  (call-with-output-file (string-append fixture "/release-builder")
    (lambda (port) (display "release" port)))
  (join-thread build-thread)
  (assert (not (file-exists? (string-append fixture "/build-failed")))
          "scenario C: build failed")
  (assert (valid-path? a output) "scenario C: built output not valid afterwards")
  (close-connection build-conn))

(close-connection b)
(close-connection a)
(format #t "collector-invalid: PASS~%")
(force-output)
(primitive-exit 0)
