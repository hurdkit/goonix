# GNU Guix --- Functional package management for GNU
#
# This file is part of GNU Guix.
#
# GNU Guix is free software: you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.

if BUILD_HASKELL_DAEMON

bin_PROGRAMS =
noinst_LIBRARIES =
BUILT_SOURCES += daemon/src/Goonix/Config.hs
CLEANFILES += daemon/src/Goonix/Config.hs guix-daemon guix-sandbox \
  guix-daemon.tmp guix-sandbox.tmp goonix-ca-scan goonix-ca-scan.tmp

# goonix: the out-of-process CA decoder must ship in the Haskell package too.
# The C++ target graph (nix/local.mk, nix/goonix.mk) is not included in this
# mode, so build the helper here from the same sources, against the same
# libutil objects and libarchive, and install it into libexec.  The daemon's
# default helper path is the make-expanded libexecdir (Goonix.Config), so the
# installed package finds it with no GOONIX_DEEP_SCAN_HELPER override.
if HAVE_LIBARCHIVE
BUILT_SOURCES += goonix-ca-scan
goonix-ca-scan: $(top_srcdir)/nix/goonix-ca-scan.cc \
    $(top_srcdir)/nix/libutil/util.cc $(top_srcdir)/nix/libutil/affinity.cc \
    nix/config.h
	$(AM_V_CXX)$(CXX) $(DEFS) $(DEFAULT_INCLUDES) \
	  -I$(top_srcdir)/nix/libutil $(LIBARCHIVE_CFLAGS) \
	  $(CPPFLAGS) -std=c++20 -O2 -Wall $(CXXFLAGS) $(LDFLAGS) \
	  -o $@.tmp $(top_srcdir)/nix/goonix-ca-scan.cc \
	  $(top_srcdir)/nix/libutil/util.cc $(top_srcdir)/nix/libutil/affinity.cc \
	  -lz $(LIBARCHIVE_LIBS); \
	  mv $@.tmp $@
endif HAVE_LIBARCHIVE

# The sandbox helper is built in the source tree with the daemon, so Guix's
# existing GUIX_SANDBOX override and tests can select this exact binary.
guix-sandbox: $(top_srcdir)/daemon/sandbox/guix-sandbox.cc $(top_srcdir)/daemon/cbits/helpers.c
	$(AM_V_GEN)$(CC) $(CPPFLAGS) $(CFLAGS) -O2 -c \
	  $(top_srcdir)/daemon/cbits/helpers.c -o $@-helpers.o && \
	$(CXX) $(CPPFLAGS) $(AM_CXXFLAGS) $(CXXFLAGS) -std=c++17 \
	  -O2 -Wall -Wextra -Wpedantic $(LDFLAGS) $(LDLIBS) -o $@.tmp \
	  $(top_srcdir)/daemon/sandbox/guix-sandbox.cc $@-helpers.o && \
	mv $@.tmp $@
# Keep the direct build independent of Cabal's package database and of Hackage.
# Four capabilities at most (-maxN4), not one for each processor: the daemon
# mostly waits for what it started and hashes a few outputs at once.  No
# parallel collection (-qg): it keeps little alive, so a collection is short,
# and collecting in parallel costs more in waiting than it saves.
DAEMON_GHC_FLAGS = -O2 -Wall -Wcompat -Widentities -Wredundant-constraints \
  -threaded -rtsopts "-with-rtsopts=-maxN4 -qg" \
  -XGHC2024 -XStrictData -package process -package directory \
  -i$(top_srcdir)/daemon/src \
  -i$(top_builddir)/daemon/src $(LIBGCRYPT_CPPFLAGS) \
  $(LIBGCRYPT_LDFLAGS) $(LIBGCRYPT_LIBS) $(SQLITE3_CFLAGS) $(SQLITE3_LIBS) \
  -lz -lbz2

# Keep source prerequisites explicit: GHC writes objects under ghc-build, not
# at the paths emitted by ghc -M. A source edit must always dirty this target.
DAEMON_SOURCES = $(shell find $(top_srcdir)/daemon/app $(top_srcdir)/daemon/src \
  $(top_srcdir)/daemon/cbits \( -name '*.hs' -o -name '*.c' -o -name '*.h' \))

guix-daemon: guix-sandbox $(DAEMON_SOURCES) daemon/src/Goonix/Config.hs
	$(AM_V_GEN)$(GHC) --make $(DAEMON_GHC_FLAGS) \
	  -outputdir daemon/ghc-build -o $@.tmp \
	  $(top_srcdir)/daemon/cbits/sockets.c \
  $(top_srcdir)/daemon/cbits/files.c \
  $(top_srcdir)/daemon/cbits/helpers.c \
  $(top_srcdir)/daemon/cbits/logs.c \
  $(top_srcdir)/daemon/cbits/hurd.c \
	  $(top_srcdir)/daemon/app/Main.hs; mv $@.tmp $@

install-exec-local: guix-daemon guix-sandbox
	$(MKDIR_P) "$(DESTDIR)$(bindir)"
	$(INSTALL_PROGRAM) guix-daemon "$(DESTDIR)$(bindir)/guix-daemon"
	$(INSTALL_PROGRAM) guix-sandbox "$(DESTDIR)$(bindir)/guix-sandbox"
if HAVE_LIBARCHIVE
	$(MKDIR_P) "$(DESTDIR)$(libexecdir)"
	$(INSTALL_PROGRAM) goonix-ca-scan "$(DESTDIR)$(libexecdir)/goonix-ca-scan"
endif HAVE_LIBARCHIVE

uninstall-local: uninstall-haskell-daemon
uninstall-haskell-daemon:
	rm -f "$(DESTDIR)$(bindir)/guix-daemon" "$(DESTDIR)$(bindir)/guix-sandbox"
if HAVE_LIBARCHIVE
	rm -f "$(DESTDIR)$(libexecdir)/goonix-ca-scan"
endif HAVE_LIBARCHIVE

daemon/src/Goonix/Config.hs: Makefile guix/store/schema.sql
	$(AM_V_GEN)$(MKDIR_P) daemon/src/Goonix; \
	$(GUILE) --no-auto-compile $(top_srcdir)/daemon/make-config.scm \
	  "$@" "$(storedir)" "$(localstatedir)/guix" \
	  "$(localstatedir)/log/guix" "$(sysconfdir)/guix" "$(bindir)" \
	  "$(libexecdir)" "$(localedir)" "$(guix_system)" "$(GUIX_SUBSTITUTE_URLS)" \
	  "$(top_srcdir)/guix/store/schema.sql" "$(SLIRP4NETNS)"

else !BUILD_HASKELL_DAEMON
# The Haskell build owns a different target graph.  Force the existing C++
# target to relink when configure switches back, even if a stub is newer.
.PHONY: guix-daemon
endif !BUILD_HASKELL_DAEMON

EXTRA_DIST += \
  daemon/cabal.project daemon/guix-daemon.cabal daemon/local.mk \
  daemon/make-config.scm daemon/app/Main.hs \
  daemon/src/Goonix/Failure.hs daemon/src/Goonix/Store/Wire.hs \
  daemon/src/Goonix/Store/Base32.hs daemon/src/Goonix/Store/Hash.hs \
  daemon/src/Goonix/Store/Database.hs daemon/src/Goonix/Store/ReadOnly.hs \
  daemon/src/Goonix/Store/Settings.hs daemon/src/Goonix/Store/Server.hs \
  daemon/src/Goonix/Store/Config.hs daemon/src/Goonix/Store/Socket.hs \
  daemon/src/Goonix/Store/GuixProgram.hs \
  daemon/src/Goonix/Store/Open.hs \
  daemon/src/Goonix/Store/Plain.hs \
  daemon/src/Goonix/Store/Substitute.hs daemon/src/Goonix/Store/Archive.hs daemon/src/Goonix/Build/Engine.hs daemon/src/Goonix/Build/Offload.hs daemon/src/Goonix/Build/Scheduler.hs daemon/src/Goonix/Build/Shared.hs daemon/src/Goonix/Build/Wait.hs daemon/cbits/sockets.c daemon/cbits/files.c daemon/cbits/hurd.c \
  daemon/test/hurd-build-processes.c daemon/test/hurd-build-processes.sh \
  daemon/src/Goonix/Store/Path.hs daemon/src/Goonix/Store/Derivation.hs \
  daemon/src/Goonix/Store/Nar.hs daemon/src/Goonix/Store/References.hs \
  daemon/src/Goonix/Store/Ca.hs \
  daemon/src/Goonix/Store/DeepScan.hs daemon/src/Goonix/Store/RecordSignature.hs \
  daemon/test/record-signature/Main.hs \
  daemon/src/Goonix/Build/CaDecision.hs daemon/src/Goonix/Build/Runtime.hs \
  daemon/src/Goonix/Build/Graph.hs daemon/src/Goonix/Build/Scheduler.hs \
  daemon/src/Goonix/Build/Leftovers.hs daemon/src/Goonix/Build/AtExit.hs \
  daemon/test/scheduler/Main.hs \
  daemon/test/shared-scheduler/Main.hs daemon/test/shared-scheduler.sh \
  daemon/test/scheduler/Goonix/Build/Scheduler/Model.hs \
  daemon/test/scheduler/Goonix/Build/Scheduler/Differential.hs \
  daemon/test/runtime-cancellation.hs daemon/test/runtime-cancellation.sh \
  daemon/test/temporary-roots-read.hs daemon/test/temporary-roots-read.sh \
  daemon/test/path-contents.hs daemon/test/path-contents.sh \
  daemon/test/file-limit.scm daemon/test/file-limit.sh \
  daemon/test/translator-node.scm daemon/test/translator-node.sh \
  daemon/test/ca-names.scm daemon/test/ca-names.sh \
  daemon/test/memory-bound.scm daemon/test/memory-bound.sh \
  daemon/test/import-interrupted.scm daemon/test/import-interrupted.sh \
  daemon/test/long-lists.scm daemon/test/long-lists.sh \
  daemon/test/gc-listing.scm daemon/test/gc-listing.sh \
  daemon/test/store-operations.scm daemon/test/store-operations.sh \
  daemon/test/store-operations-helper.sh daemon/test/build-operations.scm \
  daemon/test/store-operations-sync.c \
  daemon/test/upload-work.sh \
  daemon/test/upload-answers.scm daemon/test/upload-answers.sh \
  daemon/test/wanted-outputs.scm daemon/test/wanted-outputs.sh \
  daemon/test/wanted-outputs-substituter.scm \
  daemon/test/engine-disconnect.scm daemon/test/engine-disconnect.sh \
  daemon/test/engine-disconnect-completed.scm daemon/test/engine-disconnect-owner.scm \
  daemon/test/engine-disconnect-retry.scm daemon/test/engine-disconnect-waiter.scm \
  daemon/test/engine-downloads.scm daemon/test/engine-downloads.sh \
  daemon/test/engine-goal-failure.scm daemon/test/engine-goal-failure.sh \
  daemon/test/engine-goal-mode.scm daemon/test/engine-goal-mode.sh \
  daemon/test/engine-no-jobs.scm daemon/test/engine-no-jobs.sh \
  daemon/test/engine-scheduler.scm daemon/test/engine-scheduler.sh \
  daemon/test/engine-semantics.scm daemon/test/engine-semantics.sh \
  daemon/test/wanted-outputs-runtime.hs daemon/test/wanted-outputs-runtime.sh \
  daemon/test/build-leftovers.scm daemon/test/build-leftovers.sh \
  daemon/test/build-log-close.scm daemon/test/build-log-close.sh \
  daemon/test/log-lines.scm daemon/test/log-lines.sh \
  daemon/test/child-descriptors.scm daemon/test/child-descriptors.sh \
  daemon/test/stale-sandboxes.sh \
  daemon/test/offload-hooks.scm daemon/test/offload-hooks.sh daemon/test/offload/hooks-helper.sh \
  daemon/test/sandbox-removal.hs daemon/test/sandbox-removal.sh \
  daemon/test/builder-malloc.scm daemon/test/builder-malloc.sh \
  daemon/test/build-outputs.scm daemon/test/build-outputs.sh \
  daemon/test/delete-mounted.c daemon/test/delete-mounted.sh \
  daemon/test/at-exit.hs daemon/test/at-exit.sh \
  daemon/test/end-group.c daemon/test/end-group.sh \
  daemon/test/spawn-group.c daemon/test/spawn-group.sh \
  daemon/test/ca-decision/Main.hs \
  daemon/test/ca-vectors/Main.hs \
  daemon/test/ca-leftover/Main.hs daemon/test/ca-leftover.sh \
  daemon/test/rewrite-mode/Main.hs daemon/test/rewrite-mode.sh \
  nix/libstore/rewrite-mode-probe.cc \
  daemon/test/dedup-mode/Main.hs daemon/test/dedup-mode.sh \
  daemon/test/dedup-settings/Main.hs daemon/test/dedup-settings.sh \
  daemon/test/platform-contract/Main.hs daemon/test/platform-contract.sh \
  nix/libstore/dedup-probe.cc \
  daemon/test/delete-mode/Main.hs daemon/test/delete-mode.sh \
  nix/libstore/delete-probe.cc \
  daemon/test/register-mode/Main.hs daemon/test/register-mode.sh \
  nix/libstore/register-probe.cc \
  daemon/test/reserved-mode/Main.hs daemon/test/reserved-mode.sh \
  nix/libstore/reserved-probe.cc \
  daemon/test/inverse-mode/Main.hs daemon/test/inverse-mode.sh \
  nix/libstore/inverse-probe.cc \
  daemon/test/order-mode/Main.hs daemon/test/order-mode.sh \
  nix/libstore/order-probe.cc \
  daemon/test/same-mode/Main.hs daemon/test/same-mode.sh \
  nix/libstore/same-probe.cc \
  daemon/test/inverse-sibling-boundary.hs daemon/test/inverse-sibling-boundary.sh \
  daemon/test/symlink-concurrent.hs daemon/test/symlink-concurrent.sh \
  daemon/test/rewrite-boundary.hs daemon/test/rewrite-boundary.sh \
  daemon/test/rewrite-speed/Main.hs daemon/test/rewrite-speed.sh \
  nix/libstore/rewrite-speed-probe.cc \
  daemon/test/rewrite-boundary-mode/Main.hs daemon/test/rewrite-boundary-mode.sh \
  nix/libstore/rewrite-boundary-probe.cc \
  daemon/test/gcroot-mode/Main.hs daemon/test/gcroot-mode.sh \
  nix/libstore/gcroot-probe.cc \
  daemon/test/deep-scan-timeout.hs daemon/test/deep-scan-timeout.sh \
  daemon/proxy/Main.hs \
  daemon/test/wire-proxy/Main.hs daemon/test/wire-proxy/run.sh \
  daemon/test/wire-proxy/inventory.scm daemon/test/check-build-flags.scm \
  daemon/test/formats/Main.hs daemon/test/properties/Main.hs \
  daemon/test/archive-import/Main.hs \
  daemon/test/readonly/RawClient.hs daemon/test/readonly/Activate.hs \
  daemon/test/readonly/connect.c \
  daemon/test/differential/prepare-write-fixture.sh \
  daemon/test/differential/write.sh \
  daemon/test/differential/write-probe.scm \
  daemon/test/differential/archive-probe.scm \
  daemon/test/differential/build.sh \
  daemon/test/differential/prepare-readonly-fixture.sh \
  daemon/test/differential/read-only.sh daemon/test/differential/transports.sh \
  daemon/test/differential/archive.sh daemon/test/differential/archive-check.scm \
  daemon/test/differential/collector-inuse.sh daemon/test/differential/collector-seed.scm \
  daemon/test/differential/collector-watch.scm daemon/test/differential/collector-client.scm \
  daemon/test/differential/collector-resp-client.scm \
  daemon/test/differential/collector-check.scm \
  daemon/test/differential/fresh-store.sh daemon/test/differential/optimise-probe.scm \
  daemon/test/build-slots.sh daemon/test/build-slots.scm \
  daemon/test/differential/socket-startup.sh \
  daemon/test/differential/error-text.sh daemon/test/differential/error-text.scm \
  daemon/test/differential/stale-socket.c daemon/test/differential/socket-connect.c \
  daemon/test/differential/socket-query.c \
  daemon/test/differential/builtin-ci.sh daemon/test/differential/builtin-ci.scm \
  daemon/test/differential/regressions.sh \
  daemon/test/differential/reference-scan.sh daemon/test/differential/reference-scan.hs \
  daemon/test/differential/nar-read.sh daemon/test/differential/nar-read.hs \
  daemon/test/differential/cabal-modules.sh \
  daemon/test/differential/dedup-overflow.sh daemon/test/differential/dedup-overflow-test.c \
  daemon/test/differential/dedup-linkcount-test.c \
  daemon/test/differential/restore-zero-write.sh daemon/test/differential/restore-zero-write-test.c \
  daemon/test/differential/delete-hardlink.sh daemon/test/differential/delete-hardlink.hs \
  daemon/test/differential/sqlite-contention.sh daemon/test/differential/sqlite-contention.hs \
  daemon/test/differential/socket-idle.sh daemon/test/differential/socket-idle.hs \
  daemon/test/differential/closed-connection.sh daemon/test/differential/closed-connection.hs \
  daemon/test/differential/hook-reader.sh daemon/test/differential/hook-reader.hs \
  daemon/test/differential/import-unsigned.sh daemon/test/differential/import-unsigned.scm \
  daemon/test/differential/child-wait.sh daemon/test/differential/child-wait.hs \
  daemon/test/differential/authenticate-busy.sh daemon/test/differential/authenticate-busy.hs \
  daemon/test/differential/stop-drain.sh daemon/test/differential/stop-drain.scm \
  daemon/test/differential/sessions.sh daemon/test/differential/sessions.scm \
  daemon/test/differential/sessions-no-signal.scm \
  daemon/test/differential/unrelated-reference.sh \
  daemon/test/differential/unrelated-reference.scm \
  daemon/test/differential/strict-paths.sh \
  daemon/test/differential/strict-paths.scm \
  daemon/test/differential/store-read-only-mount.sh \
  daemon/test/differential/store-read-only-mount.scm \
  daemon/test/differential/symlinked-store.sh \
  daemon/test/differential/reference-specifier.sh \
  daemon/test/differential/reference-specifier.scm \
  daemon/test/differential/build-failure.sh \
  daemon/test/differential/build-failure.scm \
  daemon/test/differential/builder-location.sh \
  daemon/test/differential/builder-location.scm \
  daemon/test/differential/build-failure-hook.sh \
  daemon/test/differential/child-setup.sh \
  daemon/test/differential/child-setup.scm \
  daemon/test/spawn-failure.sh daemon/test/spawn-failure.c \
  daemon/test/differential/substitute-closure.sh \
  daemon/test/differential/substitute-closure.scm \
  daemon/test/differential/keep-valid-outputs.sh \
  daemon/test/differential/keep-valid-outputs.scm \
  daemon/test/differential/keep-valid-ca.sh \
  daemon/test/differential/keep-valid-ca.scm \
  daemon/test/differential/parallel-store-writes.sh \
  daemon/test/differential/parallel-store-writes.scm \
  daemon/test/differential/verify-repair-lock.sh \
  daemon/test/differential/verify-repair-lock.scm \
  daemon/test/differential/output-permissions.sh \
  daemon/test/differential/output-permissions.scm \
  daemon/test/differential/check-siblings.sh \
  daemon/test/differential/check-siblings.scm \
  daemon/test/differential/daemon-options.cases \
  daemon/test/differential/daemon-options.hs \
  daemon/test/differential/daemon-options-parse.sh \
  daemon/test/differential/daemon-options.sh \
  daemon/test/differential/wait-stack.sh daemon/test/differential/wait-stack.hs \
  daemon/test/differential/offload-idle.sh daemon/test/differential/offload-idle.hs \
  daemon/test/differential/offload-eof.sh daemon/test/differential/offload-eof.hs \
  daemon/test/differential/offload-flood.sh daemon/test/differential/offload-flood.hs \
  daemon/test/differential/offload-flood-helper.sh \
  daemon/test/differential/sandbox-plan-stable.hs \
  daemon/test/differential/sandbox-plan-stable.sh \
  daemon/test/differential/sandbox-environment.sh \
  daemon/test/differential/sandbox-environment.scm \
  daemon/test/differential/sandbox-environment-builder.scm \
  daemon/test/differential/root-ci-sandbox-environment.sh \
  daemon/test/differential/export-memory.sh daemon/test/differential/export-memory.scm \
  daemon/test/differential/nar-memory.sh daemon/test/differential/nar-memory.scm \
  daemon/test/differential/substitute-log-flood.sh daemon/test/differential/substitute-log-flood.scm \
  daemon/test/differential/substitute-log-flood-helper.sh \
  daemon/test/differential/substitute-silent.sh daemon/test/differential/substitute-silent.scm \
  daemon/test/differential/substitute-silent-helper.sh \
  daemon/test/differential/stress-gate.sh daemon/test/differential/stress-gate-part.sh \
  daemon/test/differential/stress-noisy-helper.sh \
  daemon/test/differential/root-ci-part.sh \
  daemon/test/differential/pidns-guard.sh daemon/test/differential/pidns-isolation.sh \
  daemon/test/differential/stress-build.scm daemon/test/differential/stress-substitute.scm \
  daemon/test/differential/stress-gc.scm daemon/test/differential/stress-roots.scm \
  daemon/test/differential/stress-watchdog.scm daemon/test/differential/stress-verify.scm \
  daemon/test/differential/build-probe.scm daemon/test/differential/build-probe-nons.sh \
  daemon/test/differential/build-probe-diag.sh \
  daemon/test/differential/nar-import-probe.scm daemon/test/differential/nar-import-probe.sh \
  daemon/test/differential/root-ci.sh daemon/test/differential/root-ci-setup.sh \
  daemon/test/differential/root-ci-seed-store.scm \
  daemon/test/differential/root-ci-client.scm daemon/test/differential/root-ci-http.sh \
  daemon/test/differential/root-ci-killuser.scm daemon/test/differential/root-ci-substitute.sh \
  daemon/test/differential/root-ci-substitute-closure.sh \
  daemon/test/differential/root-ci-keep-valid-outputs.sh \
  daemon/test/differential/root-ci-keep-valid-ca.sh \
  daemon/test/differential/root-ci-parallel-store-writes.sh \
  daemon/test/differential/root-ci-verify-repair-lock.sh \
  daemon/test/differential/root-ci-output-permissions.sh \
  daemon/test/differential/root-ci-check-siblings.sh \
  daemon/test/differential/root-ci-daemon-options.sh \
  daemon/test/differential/root-ci-daemon-options.scm \
  daemon/test/differential/ca-counted-gate.sh \
  daemon/test/differential/ca-counted-gate-part.sh \
  daemon/test/differential/ca-deep-scan-installed.sh \
  daemon/test/differential/ca-deep-scan-installed-part.sh \
  daemon/test/differential/root-ci-part.sh \
  daemon/test/differential/pidns-guard.sh daemon/test/differential/pidns-isolation.sh \
  daemon/sandbox/README.md daemon/sandbox/guix-sandbox.cc \
  daemon/sandbox/Makefile daemon/test/lib.sh daemon/test/peer-credentials.c daemon/test/seed-restore.scm \
  daemon/test/sandbox-helper-cleanup.sh daemon/test/sandbox-helper-cleanup.scm \
  daemon/test/repair.sh daemon/test/repair.scm \
  daemon/test/check-outputs.sh daemon/test/check-outputs.scm \
  daemon/test/request-errors.sh daemon/test/request-errors.scm \
  daemon/test/accept-backlog.sh daemon/test/accept-backlog.scm \
  daemon/test/accept-errors.sh daemon/test/accept-errors.scm \
  daemon/test/own-failures.sh daemon/test/own-failures.scm \
  daemon/test/processes-unseen.sh daemon/test/processes-unseen-test.c \
  daemon/test/client-profile.sh daemon/test/client-profile.scm \
  daemon/test/schema-version.sh daemon/test/schema-version.scm \
  daemon/test/database-busy.sh daemon/test/database-busy.hs \
  daemon/test/database-turns.sh daemon/test/database-turns.hs \
  daemon/test/database-wal.sh daemon/test/database-wal.hs \
  daemon/test/database-wal-client.sh daemon/test/database-wal-client.scm \
  daemon/test/homeless-shelter.sh daemon/test/homeless-shelter.scm \
  daemon/test/optimise-roots.sh daemon/test/optimise-roots.scm \
  daemon/test/ensure-path.sh daemon/test/ensure-path.scm \
  daemon/test/request-malformed.sh daemon/test/request-malformed.scm \
  daemon/test/reference-graphs.sh daemon/test/reference-graphs.scm \
  daemon/test/helper-words.sh daemon/test/helper-words.scm \
  daemon/test/replace-item.sh daemon/test/replace-item/Main.hs \
  daemon/test/deny-renameat2.c \
  daemon/test/sandbox-synthetic-gid.sh daemon/test/sandbox-synthetic-gid.scm \
  daemon/test/fixed-output-mismatch.sh daemon/test/fixed-output-mismatch.scm \
  daemon/test/fixed-output-plain.sh daemon/test/fixed-output-plain.scm \
  daemon/test/ca-temporary.sh daemon/test/ca-temporary.scm \
  daemon/test/gc-trash.sh daemon/test/gc-trash.scm \
  daemon/test/derivation-read.sh daemon/test/derivation-read.scm \
  daemon/test/derivation-inputs.sh daemon/test/derivation-inputs.scm \
  daemon/test/links-directory.sh daemon/test/links-directory.scm \
  daemon/test/dangling-output.sh daemon/test/dangling-output.scm \
  daemon/test/platform-mismatch.sh daemon/test/platform-mismatch.scm \
  daemon/test/platform-mismatch-hook.sh \
  daemon/test/fixed-output-network.sh daemon/test/fixed-output-network.scm \
  daemon/test/sandbox-probe/README.md \
  daemon/test/sandbox-probe/UPSTREAM-REUSE.md \
  daemon/test/sandbox-probe/ThreadedUnshareProbe.hs \
  daemon/test/sandbox-probe/child-inspect.c \
  daemon/test/sandbox-probe/gate.sh daemon/test/sandbox-probe/spawn.c \
  daemon/test/vectors/README.md \
  daemon/test/vectors/Generate.hs daemon/test/vectors/dump-nar.cc \
  daemon/test/vectors/hash-nar.cc daemon/test/vectors/inspect-item.cc \
  daemon/test/vectors/hash-derivations.cc \
  daemon/test/vectors/generate.sh daemon/test/compare-trs.sh \
  daemon/test/scan-real-store-fixture.sh daemon/test/scan-real-store-fixture.scm \
  daemon/test/scan-real-store.sh daemon/test/scan-real-store.scm \
  daemon/test/RESULTS.md \
  daemon/test/transcripts/README.md \
  daemon/test/transcripts/inventory.wire.log \
  daemon/test/transcripts/inventory-client.log

.PHONY: check-daemon-differential check-haskell-daemon-build check-cxx-daemon-build check-daemon-build-flags
check-daemon-build-flags:
	$(GUILE) --no-auto-compile $(top_srcdir)/daemon/test/check-build-flags.scm \
	  $(top_srcdir)/daemon/guix-daemon.cabal $(top_srcdir)/daemon/local.mk

check-cxx-daemon-build: check-daemon-build-flags
	./config.status --recheck
	./configure --disable-haskell-daemon
	$(MAKE) -j1 guix-daemon

check-haskell-daemon-build: check-daemon-build-flags
	./config.status --recheck
	./configure --with-ghc="$(GHC)"
	$(MAKE) -j1 guix-daemon

check-daemon-differential:
	$(AM_V_GEN)$(GHC) --make -XGHC2024 -XStrictData \
	  -i$(top_srcdir)/daemon/src -i$(top_srcdir)/daemon/test/differential \
	  $(top_srcdir)/daemon/test/differential/Main.hs \
	  -o daemon/check-differential && daemon/check-differential
