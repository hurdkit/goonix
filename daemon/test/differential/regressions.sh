#!/usr/bin/env bash
# Deterministic regression runner: the gates that need NO root and NO store, so
# CI can run them on every pin move before any daemon is started.  Each is a
# standalone script that exits non-zero on the regression it guards:
#   - cabal-modules.sh: every tracked Goonix module is in the cabal package
#     (a clean `nix build .#guix-daemon-hs` would otherwise fail to find it).
#   - dedup-overflow.sh: the dedup temp-path heap overflow canary AND the dedup
#     link-count parity harness (two C tests compiled against daemon/cbits/files.c).
#   - restore-zero-write.sh: goonix_restore_node must turn a zero-return
#     nonempty write into a deterministic EIO (not a stale errno), keep a
#     negative return's errno and retry EINTR.  One C test compiled against
#     daemon/cbits/files.c.
#   - delete-hardlink.sh: deleteTree must not chmod the file it unlinks.  A
#     deduplicated store file is hard-linked into .links (one inode, several
#     paths); the GC deleting one link while a build execs another must not strip
#     the shared inode's exec bit (the sandbox EACCES race).  Compiles the daemon's
#     Files.hs; FAILS pre-fix (mode 0555 -> 0644), PASSES after.
#   - sqlite-contention.sh: two SQLite handles in one process must not freeze the
#     daemon when one holds the WAL write lock and the other's sqlite3_step sleeps
#     in the busy handler (the lock-taking sqlite calls must be `ccall safe').
#     Compiles the daemon's Database.hs with the probe; runs +RTS -A1m -N.
#   - socket-idle.sh: an idle client (sends nothing) must not freeze the daemon's
#     other threads; readSocket must wait through the IO manager, not a raw
#     blocking fdRead.  Compiles the daemon's Socket.hs; runs +RTS -A1m -N.
#   - closed-connection.sh: a closed connection must not be used again under the
#     number its descriptor had, and closing it must not wait for a client which
#     does not read.  Compiles the daemon's Socket.hs.
#   - hook-reader.sh: the reader of a build hook's output must not read what has
#     the descriptor's number after the hook is stopped.  Compiles the daemon's
#     Offload.hs; runs +RTS -N1.
#   - offload-eof.sh: a hook that closes its output before replying must make
#     requestOffload raise a storeError within a bounded time, not spin flooding
#     newlines (receiveLine throws at EOF, as C++ readLine).  FAILS pre-fix.
#   - offload-flood.sh: finishOffload must drain ALL of a hook's output (>64 KiB
#     with pauses) and return; the non-blocking output fd hits EAGAIN between
#     bursts, which is NOT EOF.  FAILS pre-fix (drainFd treated EAGAIN as EOF ->
#     bytes lost / hang).  Both compile the daemon sources; run +RTS -A1m -N.
#   - wait-stack.sh: waitProcessStatusNonBlocking must not accumulate memory per
#     poll.  alloca OUTSIDE the poll loop (one buffer, tail call), not inside (each
#     poll's pinned buffer + frame held alive until the child exits).  Waits on a
#     12s child under -K64k -T, samples live bytes: FAILS pre-fix (live grows ~7KB/s),
#     PASSES after (flat).  Compiles the daemon's Wait.hs.
#   - authenticate-busy.sh: a request to `guix authenticate' must return while
#     another thread polls a builder, and leave no helper behind.  The daemon
#     waited for the helper with its input open, so only a garbage collection
#     ended the wait: FAILS pre-fix (the request does not return), PASSES after.
#     Compiles the daemon sources.
#   - reference-scan.sh: the search for references finds what the search at
#     every offset found, which the test keeps: hash parts at every offset
#     around chunk borders, and overlapping ones.  Compiles References.hs.
#   - nar-read.sh: the archive of a tree has its files' bytes, for sizes on
#     both sides of what one read takes, and reading small files does not take
#     a large buffer for each.  Compiles Nar.hs.
#   - dedup-settings.sh: registration-time deduplication honours
#     build-deduplicate (compiles Writing/Files against a temp store; FAILS
#     when identical files are linked despite the setting being off).
#   - store-read-only-mount.sh: a daemon whose store is a read-only mount
#     starts and writes to it (compiles nothing; needs user namespaces with
#     subordinate IDs, and is skipped without).
#   - gate-file-slot.sh: after a rebuild, a CXX run of daemon/test/gate-file.sh
#     followed by an HS run must test the Haskell daemon just built.  The CXX
#     run put the Haskell daemon back from a slot only HS runs filled: FAILS
#     pre-fix (the old daemon comes back), PASSES after.  Scratch tree, marked
#     text files for daemons; nothing is built or started.
# Fails if ANY of them fails, naming the failing test.
#
# export-memory.sh is deliberately NOT here: it needs a running daemon and a
# store fixture (it builds outputs and measures the daemon's VmHWM), so it is a
# differential daemon test, not a no-store regression.  It runs via the
# differential harness against both daemons, not in this pre-daemon runner.
#
# Usage: regressions.sh [TREE]
set -uo pipefail
# Absolute, for every test below: make gives a relative one.
root=$(CDPATH= cd -- "${1:-$(dirname "$0")/../../..}" && pwd)
here="$root/daemon/test/differential"
# A run of one test file (daemon/test/gate-file.sh) reaches this through
# check-local.
if test -n "${GOONIX_ONE_TEST_FILE-}"; then
  echo "SKIP: regressions (one test file is run; $here/regressions.sh runs them)"
  exit 0
fi
rc=0
run() { # name script...; a script ends with 77 where it cannot run
  local name=$1 status=0; shift
  echo "=== regression: $name ==="
  "$@" || status=$?
  case $status in
    0) echo "PASS: $name" ;;
    77) echo "SKIP: $name" ;;
    *) echo "FAIL: $name"
       rc=1 ;;
  esac
}
run cabal-modules bash "$here/cabal-modules.sh" "$root"
run builder-fd-hygiene bash "$root/daemon/test/builder-fd-hygiene.sh" "$root"
run dedup-overflow bash "$here/dedup-overflow.sh" "$root/daemon/cbits/files.c"
run restore-zero-write bash "$here/restore-zero-write.sh" "$root/daemon/cbits/files.c"
run delete-hardlink bash "$here/delete-hardlink.sh" "$root"
run gate-file-slot bash "$here/gate-file-slot.sh" "$root"
# These probes compile daemon modules that import the generated Goonix.Config.
# A --disable-haskell-daemon tree deliberately has no rule for that module.
if test -f "$root/daemon/src/Goonix/Config.hs"; then
  run reference-scan bash "$here/reference-scan.sh" "$root"
  run nar-read bash "$here/nar-read.sh" "$root"
  run sqlite-contention bash "$here/sqlite-contention.sh" "$root"
  run database-busy bash "$root/daemon/test/database-busy.sh" "$root"
  run database-turns bash "$root/daemon/test/database-turns.sh" "$root"
  run socket-idle bash "$here/socket-idle.sh" "$root"
  run closed-connection bash "$here/closed-connection.sh" "$root"
  run hook-reader bash "$here/hook-reader.sh" "$root"
  run child-wait bash "$here/child-wait.sh" "$root"
  run runtime-cancellation bash "$root/daemon/test/runtime-cancellation.sh" "$root"
  run shared-scheduler bash "$root/daemon/test/shared-scheduler.sh" "$root"
  run temporary-roots-read bash "$root/daemon/test/temporary-roots-read.sh" "$root"
  run path-contents bash "$root/daemon/test/path-contents.sh" "$root"
  run wanted-outputs-runtime bash "$root/daemon/test/wanted-outputs-runtime.sh" "$root"
  run wanted-outputs bash "$root/daemon/test/wanted-outputs.sh"
  run engine-scheduler bash "$root/daemon/test/engine-scheduler.sh"
  run engine-semantics bash "$root/daemon/test/engine-semantics.sh"
  run engine-goal-mode bash "$root/daemon/test/engine-goal-mode.sh"
  run engine-goal-failure bash "$root/daemon/test/engine-goal-failure.sh"
  run engine-downloads bash "$root/daemon/test/engine-downloads.sh"
  run engine-no-jobs bash "$root/daemon/test/engine-no-jobs.sh"
  run engine-disconnect bash "$root/daemon/test/engine-disconnect.sh"
  run log-lines bash "$root/daemon/test/log-lines.sh"
  run failed-build-cleanup bash "$root/daemon/test/failed-build-cleanup.sh"
  run sandbox-synthetic-gid bash "$root/daemon/test/sandbox-synthetic-gid.sh"
  run fixed-output-mismatch bash "$root/daemon/test/fixed-output-mismatch.sh"
  run fixed-output-plain bash "$root/daemon/test/fixed-output-plain.sh"
  run ca-temporary bash "$root/daemon/test/ca-temporary.sh"
  run gc-trash bash "$root/daemon/test/gc-trash.sh"
  run derivation-read bash "$root/daemon/test/derivation-read.sh"
  run derivation-inputs bash "$root/daemon/test/derivation-inputs.sh"
  run links-directory bash "$root/daemon/test/links-directory.sh"
  run translator-node bash "$root/daemon/test/translator-node.sh"
  run dangling-output bash "$root/daemon/test/dangling-output.sh"
  run check-outputs bash "$root/daemon/test/check-outputs.sh"
  run request-errors bash "$root/daemon/test/request-errors.sh"
  run accept-backlog bash "$root/daemon/test/accept-backlog.sh"
  run accept-errors bash "$root/daemon/test/accept-errors.sh"
  run file-limit bash "$root/daemon/test/file-limit.sh"
  run ca-names bash "$root/daemon/test/ca-names.sh"
  run memory-bound bash "$root/daemon/test/memory-bound.sh"
  run long-lists bash "$root/daemon/test/long-lists.sh"
  run gc-listing bash "$root/daemon/test/gc-listing.sh"
  run store-operations bash "$root/daemon/test/store-operations.sh"
  run upload-work bash "$root/daemon/test/upload-work.sh"
  run upload-answers bash "$root/daemon/test/upload-answers.sh"
  run own-failures bash "$root/daemon/test/own-failures.sh"
  run processes-unseen bash "$root/daemon/test/processes-unseen.sh"
  run client-profile bash "$root/daemon/test/client-profile.sh"
  run schema-version bash "$root/daemon/test/schema-version.sh"
  run homeless-shelter bash "$root/daemon/test/homeless-shelter.sh"
  run optimise-roots bash "$root/daemon/test/optimise-roots.sh"
  run ensure-path bash "$root/daemon/test/ensure-path.sh"
  run request-malformed bash "$root/daemon/test/request-malformed.sh"
  run reference-graphs bash "$root/daemon/test/reference-graphs.sh"
  run helper-words bash "$root/daemon/test/helper-words.sh"
  run import-unsigned bash "$here/import-unsigned.sh"
  run import-interrupted bash "$root/daemon/test/import-interrupted.sh"
  run platform-mismatch bash "$root/daemon/test/platform-mismatch.sh"
  run wait-stack bash "$here/wait-stack.sh" "$root"
  run offload-idle bash "$here/offload-idle.sh" "$root"
  run offload-eof bash "$here/offload-eof.sh" "$root"
  run offload-flood bash "$here/offload-flood.sh" "$root"
  run offload-hooks bash "$root/daemon/test/offload-hooks.sh"
  run authenticate-busy bash "$here/authenticate-busy.sh" "$root"
  run daemon-options-parse bash "$here/daemon-options-parse.sh" "$root"
  run dedup-settings bash "$root/daemon/test/dedup-settings.sh" "$root"
  run platform-contract bash "$root/daemon/test/platform-contract.sh" "$root"
  run child-descriptors bash "$root/daemon/test/child-descriptors.sh"
  run stale-sandboxes bash "$root/daemon/test/stale-sandboxes.sh"
  run build-log-close bash "$root/daemon/test/build-log-close.sh"
  for scenario in default-jobs mixed-jobs valid-first waiter-free owner-gone lock-held zero-limit \
                  queued-substitute queue-order queue-turns queue-gone \
                  download-free queue-own-download limit-client limit-falls; do
    run "build-slots-$scenario" env HS_BUILD_SLOTS_SCENARIO=$scenario \
      bash "$root/daemon/test/build-slots.sh" "$root/.scratch/build-slots-$scenario"
  done
  run archive bash "$here/archive.sh"
  run build-failure bash "$here/build-failure.sh"
  run daemon-options bash "$here/daemon-options.sh" "$root/.scratch/daemon-options" "$root/guix-daemon"
  run collector-inuse bash "$here/collector-inuse.sh" "$root/guix-daemon"
  run read-only bash "$here/read-only.sh"
  run store-read-only-mount bash "$here/store-read-only-mount.sh" "$root/guix-daemon"
  run transports bash "$here/transports.sh"
  run optimise-probe bash "$here/fresh-store.sh" "$here/optimise-probe.scm"
else
  echo 'SKIP: Haskell compile regressions (configured without the Haskell daemon; generated Goonix.Config.hs is absent)'
fi
if test -x "$root/guix-sandbox"; then
  run sandbox-plan-stable bash "$here/sandbox-plan-stable.sh" "$root"
else
  echo "SKIP: sandbox-plan-stable (build guix-sandbox to enable its parser check)"
fi
if test $rc -eq 0; then
  echo "ALL REGRESSIONS PASS"
else
  echo "REGRESSIONS FAILED"
fi
exit $rc
