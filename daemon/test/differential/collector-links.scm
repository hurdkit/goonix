;; The collector must free what it deletes on a deduplicated store,
;; for files and for directory items, and count as the C++ daemon counts.
;; This probe runs against BOTH daemons (collector-links.sh); the harness
;; compares the printed lines (deleted sets as store names with the hash
;; part removed, freed figures, orphan counts) between the two runs, so
;; the expected values come from the C++ run itself.  The probe asserts
;; only what any correct collector must do: rooted items survive,
;; reported-deleted items are gone from disk, and after an unbounded
;; collection no .links entry has link count 1.  Bounded scenarios print
;; their deleted sets without asserting them: how far a bounded
;; collection gets is the daemon's accounting, measured differentially.
;;
;; Scenario A (live sharer): two dead paths and one rooted path share one
;; deduplicated file; a small dead file rides along.
;; Scenario B (bounded files): six dead paths share one file; collect
;; with min-freed = 3 * size.
;; Scenario C (directories, unbounded): two dead directory items share
;; one big file inside a tree; a rooted directory item shares it too;
;; one dead directory has only small files.
;; Scenario D (directories, bounded): four dead directory items share
;; one big file; collect with min-freed = 3 * size (the same multiple as
;; scenario B).  C++ counts a moved directory's narSize toward the limit
;; (bytesInvalidated), so the bounded run may legitimately stop with one
;; directory undeleted; the differential comparison pins the behaviour.
(use-modules (guix store) (ice-9 ftw) (srfi srfi-1) (srfi srfi-11))

(define (assert condition message)
  (unless condition (error message)))

(define socket (getenv "COL_SOCKET"))
(define store-dir (getenv "NIX_STORE_DIR"))
(define fixture (getenv "COL_FIXTURE"))

(define (links-entries)
  (let ((dir (string-append store-dir "/.links")))
    (if (file-exists? dir)
        (map (lambda (name) (string-append dir "/" name))
             (filter (lambda (x) (not (member x '("." ".."))))
                     (scandir dir)))
        '())))

(define (orphan-links)
  (filter (lambda (entry) (= 1 (stat:nlink (stat entry))))
          (links-entries)))

(define (store-name path)
  (let ((base (basename path)))
    (if (> (string-length base) 33)
        (substring base 33)
        base)))

(define (show-deleted label deleted)
  ;; Names first, THEN sort: sorting the full paths would order by hash,
  ;; which differs between the two daemons' fixtures and means nothing.
  (format #t "~a-deleted: ~a~%" label
          (string-join (sort (map store-name deleted) string<?) " ")))

(define (show-deleted-count label deleted)
  (format #t "~a-deleted-count: ~a~%" label (length deleted)))

(define (check-deleted-gone deleted)
  (for-each (lambda (p)
              (assert (not (file-exists? p))
                      (string-append "reported deleted but still on disk: "
                                     p)))
            deleted))

(define store (open-connection socket))
(set-build-options store #:use-substitutes? #f)

(define big-size 16384)
(define payload-x (make-string big-size #\x))

;; --- Scenario A: shared file with a live sharer.
(define live-a #f)
(let* ((live (add-text-to-store store "col-links-live" payload-x))
       (dead1 (add-text-to-store store "col-links-dead-1" payload-x))
       (dead2 (add-text-to-store store "col-links-dead-2" payload-x))
       (small (add-text-to-store store "col-links-small" "s")))
  (add-permanent-root live)
  (set! live-a live)
  (assert (>= (length (links-entries)) 1)
          "fixture: expected a deduplicated .links entry")
  (let-values (((deleted freed) (collect-garbage store)))
    (assert (not (member live deleted)) "scenario A: rooted path collected")
    (assert (file-exists? live) "scenario A: rooted file deleted")
    (check-deleted-gone deleted)
    (show-deleted "A" deleted)
    (format #t "A-freed: ~a~%" freed)
    (format #t "A-orphans: ~a~%" (length (orphan-links)))
    (assert (null? (orphan-links))
            "scenario A: a .links entry with link count 1 remains")))

;; --- Scenario B: bounded collection over six paths sharing one file.
(let* ((payload (make-string big-size #\y))
       (deads (map (lambda (i)
                     (add-text-to-store store
                                        (string-append "col-maxfreed-"
                                                       (number->string i))
                                        payload))
                   (iota 6))))
  (let-values (((deleted freed) (collect-garbage store (* 3 big-size))))
    (check-deleted-gone deleted)
    ;; Bounded collection: WHICH dead paths die is order-dependent
    ;; (C++ shuffles, the Haskell collector walks database order), so the
    ;; harness compares the count and the freed figure.  What must hold
    ;; here: everything deleted was in this scenario's dead set.
    (for-each (lambda (p)
                (assert (member p deads)
                        (string-append "scenario B: deleted a path outside "
                                       "the dead set: " p)))
              deleted)
    (assert (file-exists? live-a)
            "scenario B: the rooted live path from scenario A is gone")
    (show-deleted-count "B" deleted)
    (format #t "B-freed: ~a~%" freed)
    (format #t "B-orphans: ~a~%" (length (orphan-links)))))

;; --- Directory fixtures: each item is a tree with one big shared file.
(define tree-dir (string-append fixture "/tree"))
(mkdir tree-dir)
(call-with-output-file (string-append tree-dir "/big")
  (lambda (port) (display payload-x port)))
(call-with-output-file (string-append tree-dir "/small")
  (lambda (port) (display "s" port)))

(define small-tree-dir (string-append fixture "/small-tree"))
(mkdir small-tree-dir)
(call-with-output-file (string-append small-tree-dir "/only")
  (lambda (port) (display "tiny" port)))

;; --- Scenario C: dead directories, unbounded collection.
(define live-c #f)
(let* ((live-dir (add-to-store store "col-dir-live" #t "sha256" tree-dir))
       (dead-dir1 (add-to-store store "col-dir-dead-1" #t "sha256" tree-dir))
       (dead-dir2 (add-to-store store "col-dir-dead-2" #t "sha256" tree-dir))
       (dead-small (add-to-store store "col-dir-small" #t "sha256"
                                 small-tree-dir)))
  (add-permanent-root live-dir)
  (set! live-c live-dir)
  (let-values (((deleted freed) (collect-garbage store)))
    (assert (not (member live-dir deleted)) "scenario C: rooted dir collected")
    (assert (file-exists? live-dir) "scenario C: rooted dir deleted")
    (check-deleted-gone deleted)
    (show-deleted "C" deleted)
    (format #t "C-freed: ~a~%" freed)
    (format #t "C-orphans: ~a~%" (length (orphan-links)))
    (assert (null? (orphan-links))
            "scenario C: a .links entry with link count 1 remains")))

;; --- Scenario D: dead directories, bounded collection.
(let* ((deads (map (lambda (i)
                     (add-to-store store
                                   (string-append "col-dir-maxfreed-"
                                                  (number->string i))
                                   #t "sha256" tree-dir))
                   (iota 4))))
  (let-values (((deleted freed) (collect-garbage store (* 3 big-size))))
    (check-deleted-gone deleted)
    (for-each (lambda (p)
                (assert (member p deads)
                        (string-append "scenario D: deleted a path outside "
                                       "the dead set: " p)))
              deleted)
    (assert (file-exists? live-c)
            "scenario D: the rooted live directory from scenario C is gone")
    (assert (file-exists? live-a)
            "scenario D: the rooted live path from scenario A is gone")
    (show-deleted-count "D" deleted)
    (format #t "D-freed: ~a~%" freed)
    (format #t "D-orphans: ~a~%" (length (orphan-links)))))

(format #t "collector-links: PASS~%")
(force-output)
(primitive-exit 0)
