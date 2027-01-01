# Deliberate differences from the C++ daemon

Every intentional behaviour difference must name the affected item in the
behaviour inventory.  Incidental differences found by differential testing
are defects, not entries here.

The process model is one threaded process rather than one process per client
(H5; inventory 1.1). Each client still has its own SQLite connection. Database
statements and transactions on one client's connection are serialized against
that connection's concurrent engine jobs, so one client registering a path can
make another job of the same client wait for a query. Other clients' ordinary
queries do not take that per-connection lock. In WAL mode, path registrations
in this process take turns, from the first read of the transaction through
commit or rollback. Readers on other connections need no such turn. A retry
after a conflict with another writer takes a fresh turn. Client startup
briefly shares a process-wide lock for SQLite WAL setup, schema creation,
and statement preparation. The C++ daemon instead isolates each client in
its own process.
  The client PID is not written over `argv[1]`
(inventory 1.1 and 9.25).  A vanished client is handled by cancelling its
Haskell thread rather than by the `SIGPOLL` flag (inventory 1.3).

`SIGTERM`, `SIGINT` and `SIGHUP` ask the daemon to stop; they do not end it at
once (inventory 1.3 and 9.25). The C++ daemon leaves all three at their default
action in its listening process: the signal ends that process, nobody new is
accepted, and each connected client keeps its own process, which runs in a
session of its own and serves it to the end. One process cannot both end and
keep serving. On the first of these signals this daemon closes its listening
sockets, so that new clients are refused as they are once the C++ listening
process is gone; serves every connected client until that client disconnects
or has had no work for 30 seconds without a break; and then ends by that
signal, so that whoever waits for it sees the status the C++ listening process
gives. A signal that was being ignored when the daemon started stays ignored,
as it does there. The socket file is left in place, as it is there. What
differs:

- The process that was signalled stays alive until its last client is gone.
  The C++ listening process is gone at once; what stays there are the clients'
  own processes, under other PIDs.
- A connection without work for 30 seconds is closed, counted from the end of
  its last operation, also one before the signal. A C++ session process serves
  its client for as long as it stays connected. So a client which leaves the
  connection alone for longer than that between two requests is cut off here,
  and one which keeps asking more often keeps this daemon alive.
- Whoever sends `SIGKILL` after a grace period ends the daemon and its
  clients' connections with it. The builders, in process groups of their
  own, are not ended with it and can keep running until they end. A signal
  for the C++ listening process, or for its process group, does not reach the
  clients' processes.
- While it waits, the daemon has said so once on its standard error, with the
  PIDs of the clients it waits for. With no client connected it says nothing.
- A further `SIGTERM`, `SIGINT` or `SIGHUP` changes nothing while it waits.
  There is no per-client process to signal either: the C++ daemon ends one
  client's session, with "interrupted by the user", when that session's
  process gets one of the three; here a session ends when its client
  disconnects, or, during a stop, when it has had no work for 30 seconds.

`daemon/test/differential/stop-drain.sh` runs against either daemon: a client
with a build in flight and a second, idle connection; the signal; no new
connection; the build's result, and further requests with pauses on the same
connection; the daemon gone afterwards, by the signal. For this daemon it also
checks that the process is still there while a client is.
`daemon/test/shutdown-sigterm.sh` checks the 30 seconds.

`guix processes` reads the sessions of the C++ daemon in `/proc`: a process per
session, with the client's PID as its second argument, the lock files of its
builds among its open files and its builders among its children. The sessions
of this daemon are threads of one process and show none of that. The daemon
keeps those facts itself and gives them to a client that asks, with operation
85 of the worker protocol, `wopQuerySessions` (inventory 1.6 and 9.25). The
operation takes no argument and returns one list of strings: the version of
the layout; the daemon's PID; then, for each session other than the asking
one, its number, the PID of its client, the number of its lock files followed
by their names, and the number of its child processes followed by their
PIDs. `(guix daemon-sessions)` makes of that the sessions `guix processes`
prints, beside the ones it finds in `/proc`.

The C++ daemon has the operation too and answers it with the version of the
layout, its PID and no session: `/proc` shows every one of its sessions, and
one named in the answer as well would be listed twice.

The operation is goonix's, as are the three queries of content addressing
(operations 82 to 84) and the `goonix-deep-scan` setting: upstream's protocol
has none of them. In this both daemons are the same. They announce upstream's
protocol version, which means what it means upstream, and say that they know
these operations with a signal that upstream does not read: in the word of
the greeting that holds the version, above the sixteen bits of major and
minor version, a tag in bits 24 to 31 and a level in bits 16 to 23. The
client of goonix puts the same in the word it sends. A daemon answers one of
these operations only for a client that gave the signal, and refuses it for
any other as it refuses an operation that does not exist; it takes the
setting from a client that is not trusted only if that client gave the
signal. The client sends them only to a daemon that gave the signal. So
`(guix daemon-sessions)` asks a daemon only if it gave the signal. A daemon
that gave none, upstream's among them and goonix's from before the signal,
whatever version it announces, is not asked: it would refuse, end the
connection that asked and write "invalid operation 85" on its standard
error. What `guix processes` shows for this daemon differs from what it shows
for the C++ daemon:

- `SessionPID` is the daemon's PID for every session: there is no other
  process. The sessions are told apart by their numbers. `guix processes`
  prints the number of a session that its daemon reported in a
  `SessionNumber` field after `SessionPID`. In its normalized format, where
  the `PID` of a `Session` record is the key that `Lock` and `ChildProcess`
  records refer to, the key of such a session is the daemon's PID and the
  session's number joined by a hyphen, and the descriptor of the `Session`
  records does not declare `PID` an integer. A session of the C++ daemon,
  read in `/proc`, has no number and is printed as upstream prints it.
- `LockHeld` lists the lock files of the outputs the session itself builds or
  substitutes, from before it waits for a lock until it has let go of it. A
  session that waits for a build which another session started waits inside
  the process (see the shared scheduler below) and holds no lock file. The
  C++ session that waits has the lock file open and is listed with it.
- `ChildPID` lists the session's builders and the offload hooks that build in
  their place. The helpers that a C++ session process keeps as children,
  `guix substitute` and `guix authenticate`, are children of the whole
  daemon here and are listed under no session.
- A build that goes on after the session that started it has left, because
  another session waits for it, is on no session's record.
- Lock files are given to a trusted client only: root and the user the daemon
  runs as. Those are the users to whom `/proc` shows the open files of the
  C++ session processes. A remote client is refused the operation, by
  either daemon: the PIDs mean nothing on its host.
- A daemon that has been told to stop accepts no connection and can no longer
  be asked. It has written the PIDs of the clients it waits for to its
  standard error.

`daemon/test/differential/sessions.sh` runs against either daemon, with a
client that builds on one connection, keeps a second idle and asks on a
third: for this daemon the sessions it reports, for the C++ daemon its
answer without sessions, and for both that the other connections are served,
that `(guix daemon-sessions)` asks and reads the answer, and that nothing is
refused. A second client then gives no signal in its greeting: for both
daemons it is refused the operation as one that does not exist, the
connection it asked on is ended, and it is served what upstream has.

Because one process serves every client (inventory 1.1), with the
descriptors of all of them, it raises its own soft limit on open files to the
hard one at start-up, but to no more than 65536, and serves only as many
clients at once as that leaves room for; the others wait. Builders, builtins
and the sandbox get the limit the daemon was started with, as they see it
under C++; the helpers which the daemon starts for itself keep the raised one.

Because it is one process, the daemon also creates the store and state
directories once at start-up (`initialiseState`) rather than per client as the
C++ `LocalStore` constructor does on each connection (inventory 1.1). The
observable on-disk layout after a connection differs in these incidental ways,
none of which changes the store's behaviour:

- The GC lock is `STATE/gc.lock` here, `DB/big-lock` in C++ (inventory 5.3).
  Both are process-wide exclusive locks for collection; the path is internal.
- `gcroots/auto` is created at start-up here; C++ creates it lazily when the
  first indirect root is added. Both daemons read it when finding roots.
- A database in write-ahead-log mode on a system whose SQLite has no shared
  memory, the Hurd's, is set back to a rollback journal: at start-up, under
  `DB/big-lock`, and when a connection is opened. A client whose SQLite has
  shared memory can leave it so. C++ then refuses every connection.
- A wait for a database which another holds is unbounded, as C++'s, for a
  client which is there. It ends when that client has gone, and when the daemon
  is stopping: at once for a client which has not been let in yet, else ten
  seconds into the wait. Here one process serves every client, and its stop
  would wait with them. After a minute it is told of
  once, in the daemon's log and to the client.
- `STORE/.links` is made when the daemon starts, C++ makes it at each store
  open. Here it has to be a directory of the daemon's own user, else the daemon
  does not start; C++ also takes a link to a directory.
- C++ creates the `gcroots/profiles -> profiles` symlink at store open. It is
  redundant: both root walkers scan `profiles` directly and follow a
  symlink-to-directory no further, so the symlink adds no root. It is not
  created here.
- Registration-time deduplication honours `build-deduplicate` (and
  `auto-optimise-store`), as C++ `optimisePath` honours `autoOptimiseStore`:
  with `--disable-deduplication` a newly registered path is left alone. The
  whole-store optimisation of wopOptimiseStore stays unconditional in both.

A store which is a symbolic link, or is below one, is refused with the C++
message unless `NIX_IGNORE_SYMLINK_STORE` is 1. C++ refuses each connection,
since its `LocalStore` constructor checks; here the daemon ends at start-up.

A store on a read-only mount, as Guix System and NixOS mount it, is made
writable once, at start-up, for the same reason (inventory 3.5). C++ does it in
each connection's process: a root daemon unshares that process's mount
namespace and remounts the store with `MS_REMOUNT | MS_BIND`, and the builds
that the process starts see the writable store. Here the daemon does the same
before it opens a socket or starts a helper. `unshare` moves only the calling
thread of a threaded process to the new namespace, so after the remount that
thread executes the daemon again, with the same PID, arguments, environment and
inherited sockets; every thread of the daemon and every builder and helper it
starts is then in the namespace where the store is writable. Outside it the
store stays read-only, as it does outside the C++ connection processes. What
differs:

- A daemon that is not root, on a read-only store, prints C++'s message
  ("'STORE' is read-only; make sure to mount it read-write for proper
  guix-daemon operation") and ends with status 1. The C++ daemon starts and
  refuses every client with that message. The same holds for the other
  errors of these start-up steps, such as a build users group that does not
  exist ("the group `G' specified in `build-users-group' does not exist").
- The namespace is the daemon's for its whole life, one for all clients,
  rather than one per connection.

`daemon/test/differential/store-read-only-mount.sh` runs against either daemon,
socket-activated as systemd starts it, as root of a user namespace with build
users: on a read-only bind mount of the store it adds a text and builds a
derivation, with and without the chroot; the daemon is still running afterwards
and the store is still read-only outside its namespace. A daemon that is not
root, and one whose build users group does not exist, either refuse the client
with C++'s message or end with a non-zero status after printing it; neither
ends with status 0.

The Unix-socket start-up itself matches the C++ `open_unix_domain_socket`
exactly (create the socket directory, chdir and bind the relative `./socket`,
unlink a stale socket, bind 0666 under `umask(0111)`, chdir back, listen); see
`daemon/test/differential/socket-startup.sh`.

Both daemons keep the whole NAR in memory for a recursive `AddToStore`
request (operation 7). Here `readNarSocket` checks the archive as it arrives
and joins the pieces before calling `addNarToStore`. Rewriting redirected
output paths in check mode also uses a whole NAR (`rewriteNarPaths`).
The separate archive import and export operations stream file contents.

The optional `build-separate-download-slots` setting makes a request's download
jobs count against its `build-max-download-jobs` instead of its
`build-max-jobs` (inventory 5.2). It is off by default: a client's
substitutions and builds share its `build-max-jobs`, as in the C++ daemon. The
setting is not enabled in parity comparisons and must not be enabled before
those comparisons pass and the user asks for it.

With `build-max-jobs` 0 a request that names a derivation runs one job at a
time, as with 1: substitutions run, the build hook is offered a builder as one
that cannot run here, a derivation that must be built here is built, and any
other builder is refused, as in C++. Offloaded builds therefore run one at a
time, where C++ runs as many as the hook accepts. Without substitutes and the
build hook, a derivation that need not be built here is refused at once, also
when its outputs are valid already, where C++ succeeds.

The build scheduler is shared across the clients of one daemon (HS-12;
DECISIONS.md point 2; inventory 5.1). There is one build limit and one goal per
derivation across all clients. The C++ daemon has neither: it serves each
connection in a process of its own, whose `build-max-jobs` bounds that client's
builds and substitutions and no one else's.

- Without a daemon `build-max-jobs` setting, the default shared limit is
  the number of runtime capabilities, capped by the number of usable build
  users when there is a build users group. Each request still gets one
  job by default. This changes HS-12 so that independent clients can
  build side by side as in C++.
- The greater of the daemon's limit (configured or default) and the
  highest limit of any running request applies to all builders together.
  Each request also bounds its own jobs. A client asking for one job
  cannot lower the limit for others. A falling limit stops no running builder.
- Substituters take nothing of the build limit. They have a daemon-wide limit
  of their own, eight, or the most that a running request asks for with
  `build-max-download-jobs`, so a fetch never waits for another client's build.
  C++ bounds them per client only.
- Whoever finds a limit reached waits in line. The clients take turns: one
  which has been given a slot goes behind the others which wait, and each
  client's jobs go in the order of arrival, so no client waits without end
  behind another. One whose own request is full is passed over and keeps its
  place. A job in the line holds no thread, no lock and none of its request's
  jobs. C++ has no order between clients.
- One goal per derivation: the first client to reach a derivation's build phase
  starts the build in a daemon-owned worker thread; a later client asking for
  the same derivation attaches to that goal and shares its result instead of
  starting a second builder. The goal owns its temporary roots and its store
  handle and tolerates a gone client's trace, so it outlives the client that
  started it while any other client is still interested. When the last
  interested client disconnects, the worker is killed — a single client's
  disconnect still kills its build, as before.

Goal sharing is bounded by two rules, so a client gets what it would get from
the C++ daemon, where each client has its own goals and clients meet only at the
output locks:

- Goals are shared only between Normal-mode requests. A Check or Repair request
  always runs its own build: attaching a check to a normal goal would check
  nothing, and attaching a normal request to a check goal would take "success"
  from a build that writes redirected paths and registers nothing.
- Only success is shared. The starter gets the goal's failure (it ran the build
  with its own settings); a waiter whose goal failed runs its own attempt with
  its own settings, as a waiter on the output lock would. The goal may have
  failed because of the starter's settings (max-silent-time, timeout,
  keep-failed, the substituters it allows) or a transient fault, which need not
  apply to the waiter. The failure cache, when enabled, stays the only shared
  failure, as in C++.

The lock files stay, for helpers and for other daemons: this sharing is
in-process only. Two daemon processes on one store still serialize through the
output locks and the GC lock. The observable build results are unchanged from
the C++ daemon (tests/guix-build.sh, the engine differential tests, and the
two-client build test pass identically); the difference is that the build limit,
the download limit and goal deduplication are shared across clients rather than
per connection.

The collector no longer holds the global GC lock against the other threads of
this process for a whole collection (DECISIONS.md point 3, after parity;
inventory 5.3). A running collector learns of new roots from the other
connections through a shared STM announcement table, keyed by the store's
GC-lock path and then by each connection's temporary-root file path, and re-reads
the other connections' announcements before each deletion. A root registered
while a collection runs is therefore kept. A connection's announcements are
withdrawn when its temporary-root file is released, and the requesting
connection's own announcements are omitted, exactly as the C++ daemon omits the
requester's own temporary-root file.

A new client skips the shared GC lock at temporary-root-file creation only while
THIS process's own collector holds the GC lock (a process-wide STM flag records
that); that collector reads the announcements, so the new root is still kept.
Against another process's collector — a C++ daemon or a second Haskell daemon on
the same store — the shared lock is still taken and the new client waits, because
that collector cannot see this process's announcements and the shared lock at
creation is what guarantees no temporary-root file appears after it has
enumerated the directory. So a new client waits only for another process's
collection, never for its own process's. The GC lock file is still held
exclusively for the collection, so two daemon processes on one store still
exclude each other through the lock files. The observable live/dead sets and
collection results are unchanged from the C++ daemon (tests/guix-gc.sh and the
collector tests of tests/store.scm pass identically); the difference is only that
in-process builds and clients are not blocked for the duration of their own
process's collection.

The build-user pool reads `/etc/passwd` and `/etc/group` directly rather than
calling `getgrnam`, `getpwnam`, and `getgrouplist` (inventory 4.1). This keeps
identity parsing independent of NSS modules in the static/test daemon; the
group file paths can be overridden for the guest tests. The selected group's
GID is used as the builder GID, and its members' other group entries become
supplementary groups. UID 0 and the daemon's own UID are rejected. Each lease
holds the nonblocking `STATE/userpool/UID` lock through the shared file-lock
table, so another daemon process cannot use the same build user. Unrelated
malformed passwd/group lines are ignored; selected identities are validated.

## Substitution after an incomplete closure is retried once

When a substitute of a derivation's output refers to a path that could not
be realised, the derivation's inputs are realised and the substitution of
its outputs is then tried once more, as in C++ (`retrySubstitution`,
inventory 4.2).  When that second attempt fails too, this daemon builds the
derivation.  The C++ daemon never clears `retrySubstitution`: it realises
the inputs again, which are valid by then, and tries the substitution
again, without end.  Later Nix builds, as this daemon does
(`RetrySubstitution::AlreadyRetried`).

## Embedded builder files of an output built under another name

A check, a repair, and a build beside an output that is valid already may
make an output under another name, which the builder is told in its
environment and arguments.  Outside a chroot the C++ daemon rewrites the
files embedded in the derivation (`__files`) as well; this daemon writes them
as the derivation has them.  Only a fixed output's embedded file can hold the
path of its own output, so no other derivation can see the difference.

## Putting a rebuilt item in place

Both daemons leave the item where it was when the result of a repair cannot
take its place.  The C++ daemon renames a finished output out of the chroot,
and makes a directory writable for that; this daemon copies outputs out of the
sandbox.

## Every output is copied into the store

The C++ daemon canonicalises a finished output where it is and moves it into
the store; a fixed output it first replaces by a copy of itself
(CVE-2024-27297).  This daemon copies every output, by descriptor, into new
files of its own, with the sandbox and without it.  What the store holds is
then the daemon's own, whatever still has the builder's files open or
mapped, and no mode, owner or time is set by a name in a tree which the
builder made.  That rests neither on build users nor on a sandbox or
namespaces, which the Hurd does not have.  The cost is one write of the
output.  A file with two names in an output becomes two files, as a copy or
a substitute of the item has them.

## Embedded builder-file names: a trailing slash is refused earlier

`materialiseGoonixFiles` rejects the same NAMES as C++ on all 21 probed cases,
including every traversal form (`..`, `a/../b`, `./a`, `a/.`, `a/..`, absolute
paths, backslashes, interior empty components). The empty name is accepted by
both. Pinned by `daemon/test/embedded-mode.sh`, which drives the real C++
function and compares the accept/reject verdict.

For a name ending in `/` (`a/`, `a/b/`, `x/`) the two sides differ in WHERE the
refusal happens, not in whether it happens:

- C++ `std::getline` yields no trailing empty field, so the component check
  passes; `createDirs` then creates the directory and `writeFile` fails with
  `writing file '.../a/': Is a directory`. The directory is left behind.
- Haskell splits with `C.split '/'`, which keeps the trailing empty component,
  so the name check refuses it first with `invalid embedded builder file 'a/'`
  and nothing is created.

Both refuse the write, so no builder file is ever materialised through a
trailing-slash name. The Haskell message is the name-validation one and no stray
directory is created. Not treated as a defect.

## Substitutability queries leave reserved names out

The C++ daemon reads the path lists of the two substitutability queries
strictly, and so refuses a list that holds a goonix token or placeholder.  A
client's build plan asks about every output of its inputs, and the output of
an addressed derivation has such a name until it is built.  This daemon leaves
these names out of what it asks the substituters, and refuses every other
string that names no store item, as C++ does.
`daemon/test/differential/reserved-name.sh` asks both queries.

## The build chroot is made in the state directory

The C++ daemon makes the chroot of a build beside the derivation in the
store (`STORE/DRV.chroot/top`) and moves the outputs that the builder wrote
there into the store.  This daemon makes it in its state directory
(`STATE/build/goonix-sandbox-...`) and copies them (inventory 4.4).  Moving
it would change how outputs are installed; it is left as it is.  The
builder sees the same chroot in both: the same entries, modes and owners,
mounts, files of `/etc`, identity, personality, umask, signals and
descriptors.  It can tell the two apart only by the root of the chroot's
mount in `/proc/self/mountinfo` (the fourth field), the path of the
directory on the host, which it cannot reach.
`daemon/test/differential/sandbox-environment.sh` compares what a builder
sees under both daemons and leaves that field out.

## On the Hurd, a builder's malloc runs without fastbins

This daemon adds `GLIBC_TUNABLES=glibc.malloc.mxfast=0` to the environment of
a build on the Hurd, unless the derivation sets that variable itself.  Up to
glibc 2.42, malloc changes its lists of small free blocks (fastbins) without
a lock.  On the Hurd that is safe with one processor only, and with several
the heap of Guile breaks, which runs most builders: it frees memory in a
thread of its own after a garbage collection.  Builders use the glibc of their
inputs, so a fixed glibc would mean to build everything anew.  Later versions
of glibc have no fastbins and ignore the setting.
`daemon/test/builder-malloc.sh` checks what a builder finds.

`builtin:download` is a program of the daemon's own Guix, not of an input, and
keeps the environment of the daemon.  The setting is no part of the derivation:
a build that writes its environment into its output has a line more there than
under the C++ daemon.

## A derivation is read from a plain file

This daemon reads a derivation only from a plain file, as far as its size when
opened.  C++ `readFile` takes the same size, and follows a link at the name.

## The length of a string in a request

A request string longer than 64 MiB is refused, and the connection ends; C++
takes what its 32-bit length can say. It bounds texts which a client adds
(`add-text-to-store`, `plain-file`). Files are not affected: they are sent as
archives.

A chunk of an imported archive with a malformed length or padding ends the
connection too. C++ reads the chunks after the request has begun and keeps the
connection, on a stream it can no longer follow.

## The command line

The daemon takes its command line as the C++ daemon's argp does (GNU
getopt_long; inventory 2.1): the options of the C++ table with the same
arguments, `--NAME=VALUE` or `--NAME VALUE` for a required argument, only
`--NAME=VALUE` for an optional one, `-c`, `-M`, `-?` and `-V` with their
values attached or separate, unambiguous abbreviations of the long names,
and `--` before arguments that are not options, which it refuses as C++
does.  What argp refuses ends it with status 64, a refused value with 1.
`daemon/test/differential/daemon-options.cases` lists the lines that both
daemons are checked with.  Not taken: argp's hidden debugging options
`--program-name` and `--HANG`.  The messages are worded differently.
`--rounds=0` and a negative count are taken as by C++, which then fails
every build that reads the repeat count it stored (the count less one,
wrapped around); this daemon builds once.

Several `--chroot-directory` options add up, in both daemons.
