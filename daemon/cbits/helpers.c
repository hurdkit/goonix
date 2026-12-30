/* goonix: descriptor wiring for exec-only helper processes. */
#define _GNU_SOURCE
#include <spawn.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <stdint.h>
#include <signal.h>
#include <errno.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <grp.h>
#include <stdio.h>
#include <dirent.h>
#include <time.h>
#ifdef __linux__
#include <sys/syscall.h>
#ifdef __has_include
#if __has_include(<linux/close_range.h>)
#include <linux/close_range.h>
#endif
#endif
#if defined(__NR_close_range) && !defined(SYS_close_range)
#define SYS_close_range __NR_close_range
#endif
#endif

/* One process serves every client here, where C++ forks one for each, so the
   daemon raises its own limit on open files to the hard one, but to no more
   than FILES_CAP: where there is no close_range, a child closes one number
   after the other up to the limit.  What a build runs gets the old limit back
   between fork and exec: it is to see what it sees under C++. */
#define FILES_CAP 65536
static struct rlimit files_at_start;
static int files_raised;

void goonix_raise_file_limit(void)
{
  struct rlimit limit;
  if (getrlimit(RLIMIT_NOFILE, &limit) != 0) return;
  rlim_t wanted = limit.rlim_max < FILES_CAP ? limit.rlim_max : FILES_CAP;
  if (limit.rlim_cur >= wanted) return;
  files_at_start = limit;
  limit.rlim_cur = wanted;
  files_raised = setrlimit(RLIMIT_NOFILE, &limit) == 0;
}

/* In the child, once what it is not to have is closed. */
static void builder_file_limit(void)
{
  if (files_raised) (void)setrlimit(RLIMIT_NOFILE, &files_at_start);
}

/* C++ closeMostFDs (nix/libutil/util.cc).  Builders may be spawned by
   different Haskell threads while another build owns its log pipe.  An
   unrelated inherited writer prevents EOF after this builder is reaped. */
/* KEEP, when it is not -1, stays open.  MAX_FD is sysconf(_SC_OPEN_MAX), for a
   caller between fork and exec, where sysconf is not to be called. */
static void close_builder_fds_but(int keep, long max_fd)
{
#ifdef __linux__
#ifdef SYS_close_range
  if (keep < 0) {
    if (syscall(SYS_close_range, 3U, ~0U, 0) == 0) return;
  } else if ((keep == 3 ||
              syscall(SYS_close_range, 3U, (unsigned)keep - 1, 0) == 0) &&
             syscall(SYS_close_range, (unsigned)keep + 1, ~0U, 0) == 0)
    return;
#endif
#endif
  for (long fd = STDERR_FILENO + 1; fd < max_fd; fd++)
    if (fd != keep) close((int)fd);
}

static long builder_max_fd(void)
{
  long max_fd = sysconf(_SC_OPEN_MAX);
  return max_fd < 0 ? 1024 : max_fd;
}

/* Write a short diagnostic without stdio allocation or a Haskell callback.
   This helper runs in the sandbox's forked parent-map writer. */
static void kvm_mapping_diagnostic(const char *message, int error)
{
  const char *reason = error ? strerror(error) : "";
  char text[256];
  int count = snprintf(text, sizeof(text),
    "guix-sandbox: kvm mapping: %s%s%s\n", message, error ? ": " : "", reason);
  if (count <= 0) return;
  size_t length = (size_t)count < sizeof(text) ? (size_t)count : sizeof(text) - 1;
  const char *rest = text;
  while (length != 0) {
    ssize_t written = write(STDERR_FILENO, rest, length);
    if (written > 0) { rest += written; length -= (size_t)written; }
    else if (written < 0 && errno == EINTR) continue;
    else break;
  }
}

#include <sys/types.h>

/* The signal dispositions and the signal mask that a builder of the C++
   daemon inherits.  That daemon changes few of them: each connection's
   process catches SIGINT, SIGTERM and SIGHUP (setTerminationSignalHandler in
   nix/nix-daemon/nix-daemon.cc), and SIGPOLL while it works for its client;
   it resets SIGCHLD; the builder's spawn restores SIGPIPE; a caught signal
   is reset at exec.  Every other signal that the daemon was started with
   ignored stays ignored in the builder (a shell without job control ignores
   SIGINT and SIGQUIT in what it starts in the background), and the builder
   has the daemon's signal mask.  The Haskell runtime catches some of these
   signals, SIGQUIT and SIGTSTP among them, and its threads have masks of
   their own, so the dispositions and the mask are recorded before it starts,
   from a constructor, and put back in the child that executes the builder or
   its sandbox helper. */
static sigset_t builder_ignored;
static sigset_t builder_mask;

static int reset_for_builders(int sig)
{
  return sig == SIGPIPE || sig == SIGINT || sig == SIGTERM || sig == SIGHUP ||
    sig == SIGPOLL || sig == SIGCHLD;
}

__attribute__((constructor)) static void record_builder_signals(void)
{
  sigemptyset(&builder_ignored);
  for (int sig = 1; sig < NSIG; sig++) {
    struct sigaction action;
    if (!reset_for_builders(sig) && sigaction(sig, NULL, &action) == 0 &&
        action.sa_handler == SIG_IGN)
      sigaddset(&builder_ignored, sig);
  }
  sigprocmask(SIG_BLOCK, NULL, &builder_mask);
}

/* In the child, between fork and exec: only async-signal-safe calls. */
static void builder_signals(void)
{
  for (int sig = 1; sig < NSIG; sig++) {
    if (sigismember(&builder_ignored, sig) == 1) signal(sig, SIG_IGN);
    else if (reset_for_builders(sig)) signal(sig, SIG_DFL);
  }
  sigprocmask(SIG_SETMASK, &builder_mask, NULL);
}

/* Whether ERROR says that descriptors or memory are short, and so nothing
   about what was looked for. */
static int short_of_means(int error)
{
  return error == EMFILE || error == ENFILE || error == ENOMEM;
}

/* Read /proc/PID/stat into BUFFER, of SIZE bytes; -1 when it cannot be, with
   errno 0 when there is nothing to read. */
static int read_process_stat(const char *pid, char *buffer, size_t size)
{
  char path[288];
  snprintf(path, sizeof(path), "/proc/%s/stat", pid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  size_t length = 0;
  while (length < size - 1) {
    ssize_t n = read(fd, buffer + length, size - 1 - length);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    length += n;
  }
  close(fd);
  buffer[length] = '\0';
  if (length > 0) return 0;
  errno = 0;
  return -1;
}

#ifdef __linux__
/* Does process PID have UID as its real, effective or saved user id?  -1 when
   that cannot be told for want of descriptors or memory. */
static int process_of_user(const char *pid, uid_t uid)
{
  char path[288], line[256];
  snprintf(path, sizeof(path), "/proc/%s/status", pid);
  FILE *status = fopen(path, "re");
  if (status == NULL) return short_of_means(errno) ? -1 : 0;
  int found = 0;
  unsigned real, effective, saved;
  while (fgets(line, sizeof(line), status) != NULL)
    if (sscanf(line, "Uid: %u %u %u", &real, &effective, &saved) == 3) {
      found = real == uid || effective == uid || saved == uid;
      break;
    }
  fclose(status);
  return found;
}
#endif

/* What live_processes gives when it cannot look for want of descriptors or
   memory: one process may be left, so that nothing is taken to be gone. */
static int cannot_look(DIR *proc, int error, char *ids, size_t ids_len)
{
  if (proc != NULL) closedir(proc);
  if (ids_len > 0)
    snprintf(ids, ids_len, "cannot be looked for: %s", strerror(error));
  errno = error;
  return 1;
}

/* The number of processes that have not ended among those of user UID, or,
   when UID is 0, of process group GROUP; -1 when there is no /proc to list.
   IDS, of IDS_LEN bytes, gets their ids, as far as it holds them. */
static int live_processes(uid_t uid, pid_t group, char *ids, size_t ids_len)
{
  DIR *proc = opendir("/proc");
  if (proc == NULL)
    return short_of_means(errno) ? cannot_look(NULL, errno, ids, ids_len) : -1;
  int found = 0;
  size_t used = 0;
  struct dirent *entry;
  char buffer[4096];
  if (ids_len > 0) ids[0] = '\0';
  while ((entry = readdir(proc)) != NULL) {
    char *end;
    long pid = strtol(entry->d_name, &end, 10);
    if (end == entry->d_name || *end != '\0' || pid <= 1) continue;
    if (read_process_stat(entry->d_name, buffer, sizeof(buffer)) < 0) {
      if (short_of_means(errno))
        return cannot_look(proc, errno, ids, ids_len);
      continue;
    }
    /* PID (NAME) STATE PPID PGRP and, fifteen fields on, the number of
       threads, where NAME may hold anything.  State Z is that of the first
       thread: a process has ended only when no other of its threads runs. */
    char *after = strrchr(buffer, ')');
    char state;
    long parent, its_group, threads = 1;
    if (after == NULL
        || sscanf(after + 1,
                  " %c %ld %ld %*s %*s %*s %*s %*s %*s %*s %*s %*s %*s %*s %*s"
                  " %*s %*s %ld",
                  &state, &parent, &its_group, &threads) < 3
        || state == 'X' || (state == 'Z' && threads <= 1))
      continue;
#ifdef __linux__
    int its = uid == 0 ? its_group == group : process_of_user(entry->d_name, uid);
    if (its < 0) return cannot_look(proc, errno, ids, ids_len);
    if (!its) continue;
#else
    if (!(uid == 0 && its_group == group))
      continue;
#endif
    found++;
    if (used + 24 < ids_len)
      used += snprintf(ids + used, ids_len - used, "%s%ld",
                       used ? ", " : "", pid);
  }
  closedir(proc);
  return found;
}

/* Pause before processes that should be gone are looked for again, briefly in
   the first second.  0 when SECONDS have passed since SINCE. */
static int pause_within(const struct timespec *since, int seconds)
{
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) return 0;
  long elapsed = (now.tv_sec - since->tv_sec) * 1000
    + (now.tv_nsec - since->tv_nsec) / (1000 * 1000);
  if (elapsed >= seconds * 1000L) return 0;
  struct timespec pause = { 0, (elapsed < 1000 ? 10 : 100) * 1000 * 1000 };
  nanosleep(&pause, NULL);
  return 1;
}

/* Equivalent to the C++ daemon's killUser: the short-lived child changes to
   the leased uid so kill(-1, SIGKILL) affects only that uid's processes.  On
   Linux kill(-1, sig) does NOT signal the calling process (man 2 kill NOTES;
   kernel/signal.c kill_something_info skips same_thread_group(p, current)), so
   the child survives the sweep and _exit(0); it is not "including itself".
   On GNU/Hurd, kill(-1, SIGKILL) does not sweep the uid's processes, so --
   as in C++ killUser -- the child kills itself and death by SIGKILL is its
   success; what a build leaves there is ended by cbits/hurd.c instead.
   The child exits 127 when setuid fails, 126 when kill fails with an errno
   other than ESRCH/EINTR.  Returns 0; 1 when a signal ended the child, which
   a process of that user can send it, so that it is to be tried again; -1
   with the reason in DIAG, in the C++ form (nix/libutil/util.cc killUser /
   statusToString), for those, a waitpid failure and a fork failure. */
static int signal_user(uid_t uid, char *diag, size_t diag_len)
{
  long max_fd = builder_max_fd();
  pid_t child = fork();
  if (child < 0) {
    if (diag) snprintf(diag, diag_len, "fork: %s", strerror(errno));
    return -1;
  }
  if (child == 0) {
    close_builder_fds_but(-1, max_fd);
    if (setuid(uid) < 0) _exit(127);
#if defined(__GNU__)
    /* C++ killUser on the Hurd: a mass kill by pid -1 does not work there,
       so the child kills itself; the parent accepts SIGKILL death below. */
    if (kill(getpid(), SIGKILL) == 0) _exit(0);
    if (errno == ESRCH) _exit(0);
    _exit(126);
#else
    while (kill(-1, SIGKILL) < 0) {
      if (errno == ESRCH) _exit(0);
      if (errno != EINTR) _exit(126);
    }
    _exit(0);
#endif
  }
  int status;
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) {
      if (diag) snprintf(diag, diag_len, "waitpid: %s", strerror(errno));
      return -1;
    }
  }
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
#if defined(__GNU__)
  /* The child killed itself, as C++ killUser expects on the Hurd. */
  if (WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL) return 0;
#endif
  if (WIFSIGNALED(status)) {
    int sig = WTERMSIG(status);
    if (diag) snprintf(diag, diag_len, "failed due to signal %d (%s)", sig,
                       strsignal(sig));
    return 1;
  }
  if (diag) {
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    if (code == 127)
      snprintf(diag, diag_len, "setting uid %u: failed with exit code 127 (setuid)",
               (unsigned)uid);
    else if (code == 126)
      snprintf(diag, diag_len, "cannot kill processes for uid %u: failed with exit code 126 (kill)",
               (unsigned)uid);
    else if (code >= 0)
      snprintf(diag, diag_len, "failed with exit code %d", code);
    else
      snprintf(diag, diag_len, "died abnormally");
  }
  errno = EIO;
  return -1;
}

/* As the C++ daemon's killUser, end every process of the leased build user
   UID, and wait up to SECONDS until they are gone.  Never those of root or of
   the user the daemon runs as.  1 with their ids in DIAG, of DIAG_LEN bytes,
   when some are left, to be called again; -1 with the reason there. */
int goonix_kill_user(uid_t uid, int seconds, char *diag, size_t diag_len)
{
  if (diag && diag_len > 0) diag[0] = '\0';
  if (uid == 0 || uid == getuid() || uid == geteuid()) {
    if (diag) snprintf(diag, diag_len, "refusing to kill processes for uid %u",
                       (unsigned)uid);
    errno = EPERM;
    return -1;
  }
  struct timespec since;
  char ids[256] = "";
  if (clock_gettime(CLOCK_MONOTONIC, &since) < 0) return -1;
  do {
    int signalled = signal_user(uid, diag, diag_len);
    if (signalled < 0) return -1;
    /* Without /proc nothing tells when they are gone. */
    if (live_processes(uid, 0, ids, sizeof(ids)) <= 0 && signalled == 0)
      return 0;
  } while (pause_within(&since, seconds));
  if (diag && ids[0] != '\0') snprintf(diag, diag_len, "%s", ids);
  errno = EBUSY;
  return 1;
}

/* End what is left of process group GROUP, which a builder running as the
   daemon's own user led, and wait up to SECONDS until it is gone.  Results as
   those of goonix_kill_user. */
int goonix_end_group(pid_t group, int seconds, char *diag, size_t diag_len)
{
  if (diag && diag_len > 0) diag[0] = '\0';
  if (group <= 1 || group == getpgrp()) {
    if (diag) snprintf(diag, diag_len, "refusing to kill process group %d", (int)group);
    errno = EPERM;
    return -1;
  }
  struct timespec since;
  char ids[256] = "";
  if (clock_gettime(CLOCK_MONOTONIC, &since) < 0) return -1;
  do {
    int found = live_processes(0, group, ids, sizeof(ids));
    /* An empty group is left alone: its number may be another's next. */
    if (found == 0) return 0;
    if (kill(-group, SIGKILL) < 0) {
      if (errno == ESRCH) return 0;
      if (diag) snprintf(diag, diag_len, "kill: %s", strerror(errno));
      return -1;
    }
    if (found < 0) return 0;
  } while (pause_within(&since, seconds));
  if (diag) snprintf(diag, diag_len, "%s", ids);
  errno = EBUSY;
  return 1;
}

/* Wait until the child PID has ended; it stays to be reaped, so that its
   number, and its group's, are nobody else's.  1 when it has ended, -1 on an
   error.  A signal that interrupts the wait is waited on again. */
int goonix_wait_ended(pid_t pid)
{
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) < 0)
    if (errno != EINTR) return -1;
  return info.si_pid != 0;
}

/* Observe a child's exit without reaping it.  The graph-helper reaper marks
   its process as no longer signalable between this call and waitpid.  WNOWAIT
   keeps the zombie and its pid allocated during that transition, so the
   deadline thread cannot signal a pid that has already been reaped. */
/* C++ initializeUserNamespace's extraGIDs path (build.cc:1666-1709).
   The caller supplies the host KVM gid observed before this helper forked.
   Do not inspect libc NSS state or group vectors in this post-fork child. */
int goonix_map_kvm_gid(pid_t target, gid_t daemon_gid, gid_t primary_guest,
                       gid_t host_gid, gid_t guest_gid)
{
  char pid[32], daemon[32], primary[32], guest[32], host[32];
  snprintf(pid, sizeof(pid), "%d", (int)target);
  snprintf(daemon, sizeof(daemon), "%u", (unsigned)daemon_gid);
  snprintf(primary, sizeof(primary), "%u", (unsigned)primary_guest);
  snprintf(guest, sizeof(guest), "%u", (unsigned)guest_gid);
  snprintf(host, sizeof(host), "%u", (unsigned)host_gid);
  char *const argv[] = {(char *)"newgidmap", pid, primary, daemon,
    (char *)"1", guest, host, (char *)"1", NULL};
  pid_t child;
  int result = posix_spawnp(&child, "newgidmap", NULL, NULL, argv, environ);
  if (result != 0) {
    kvm_mapping_diagnostic("newgidmap spawn failed", result);
    return 1;
  }
  int status;
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) {
      kvm_mapping_diagnostic("newgidmap wait failed", errno);
      return 1;
    }
  }
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
  if (WIFEXITED(status)) {
    char message[128];
    snprintf(message, sizeof(message), "newgidmap exited %d", WEXITSTATUS(status));
    kvm_mapping_diagnostic(message, 0);
  } else if (WIFSIGNALED(status)) {
    char message[128];
    snprintf(message, sizeof(message), "newgidmap received signal %d", WTERMSIG(status));
    kvm_mapping_diagnostic(message, 0);
  }
  return 1;
}

int goonix_waitid_nowait(pid_t pid)
{
#if defined(__GNU__)
  /* GNU/Hurd has no waitid(WNOWAIT).  There is no non-reaping way to observe
     the exit, and a WNOHANG waitpid here would reap the child out from
     under the caller's locked getProcessStatus (and stall its reaped
     handshake).  So return at once: the caller's locked waitpid then does
     the observing and the reaping in one step, with the same guarantee
     that the killer cannot signal a reaped pid meanwhile. */
  (void)pid;
  return 0;
#else
  siginfo_t info;
  while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) < 0) {
    if (errno != EINTR) return -1;
  }
  return 0;
#endif
}

/* C++ buildDone: whether the file system of PATH has less than LIMIT bytes
   free for the builds; false when that cannot be told. */
int goonix_less_free_than(const char *path, uint64_t limit)
{
  struct statvfs st;
  if (statvfs(path, &st) != 0) return 0;
  return (uint64_t)st.f_bavail * st.f_bsize < limit;
}

/* A child is set up between fork and exec, where only async-signal-safe
   functions may be called.  What fails there goes to the parent as the step
   and the error number, over a pipe that a successful exec closes, and the
   parent words it as C++ runChildSetup does (nix/libutil/spawn.cc). */
enum spawn_step {
  step_setsid, step_stdout, step_stderr, step_chdir, step_groups, step_gid,
  step_uid, step_lstat, step_exec, step_relative, step_outside
};

struct spawn_failure { int step; int error; };

static void fail_child(int report, int step)
{
  struct spawn_failure failure;
  failure.step = step;
  failure.error = errno;
  while (write(report, &failure, sizeof(failure)) < 0 && errno == EINTR) { }
  _exit(1);
}

/* The parent's end: whether the child reported a failure, in which case
   MESSAGE holds C++'s line for it. */
static int read_child_failure(int report, const char *program,
                              const char *work_dir, char *message,
                              size_t size, int *step)
{
  struct spawn_failure failure;
  ssize_t count;
  do count = read(report, &failure, sizeof(failure));
  while (count < 0 && errno == EINTR);
  close(report);
  if (count != (ssize_t)sizeof(failure)) return 0;

  const char *phase = "exec", *what = "", *operand = NULL, *after = "";
  int system_error = 1;
  switch (failure.step) {
  case step_setsid: phase = "setsid"; what = "creating a new session"; break;
  case step_stdout:
    phase = "earlyIOSetup"; what = "cannot dup2 log fd into stdout fd"; break;
  case step_stderr:
    phase = "earlyIOSetup"; what = "cannot dup2 log fd into stderr fd"; break;
  case step_chdir:
    phase = "chdir"; what = "changing into"; operand = work_dir; break;
  case step_groups:
    phase = "setIDs"; what = "cannot set supplementary groups"; break;
  case step_gid: phase = "setIDs"; what = "setgid failed"; break;
  case step_uid: phase = "setIDs"; what = "setuid failed"; break;
  case step_lstat: what = "getting status of"; operand = program; break;
  case step_exec: what = "executing"; operand = program; break;
  case step_relative:
    what = "not an absolute path:"; operand = program; system_error = 0; break;
  case step_outside:
    what = "derivation builder"; operand = program;
    after = " is outside the store"; system_error = 0; break;
  }
  snprintf(message, size,
    "while setting up the child process: in phase %s: %s%s%s%s%s%s%s\n",
    phase, what, operand ? " `" : "", operand ? operand : "",
    operand ? "'" : "", after, system_error ? ": " : "",
    system_error ? strerror(failure.error) : "");
  *step = failure.step;
  return 1;
}

/* Also in the parent, so that the child has its group when the spawn returns,
   whichever of the two runs first.  EACCES says that the child has run another
   program, after it did this itself. */
static void group_of_its_own(pid_t child)
{
  (void)setpgid(child, child);
}

/* End the builder PID, a child of this process, and its process group. */
int goonix_kill_builder(pid_t pid)
{
  if (pid <= 1) {
    errno = EPERM;
    return -1;
  }
  if (kill(-pid, SIGKILL) == 0) return 0;
  if (errno != ESRCH) return -1;
  /* No group: the child itself, while it is not reaped and its number is
     still its own. */
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG) < 0)
    return 0;
  if (kill(pid, SIGKILL) < 0 && errno != ESRCH) return -1;
  return 0;
}

/* Start the sandbox helper.  0: it runs; 1: it could not be started, and
   MESSAGE says why; -1: no child. */
int goonix_spawn_sandbox(const char *program, const char *plan,
                        int log_fd, gid_t host_kvm_gid, int *pid_out,
                        char *message, size_t message_size)
{
  extern char **environ;
  static const char variable[] = "GOONIX_HOST_KVM_GID=";
  char kvm[sizeof(variable) + 24];
  char **envp = environ, **copy = NULL;
  /* This value belongs to the sandbox's parent map writer, not the builder
     environment: the plan parser reads it before replacing the environment.
     The environment is made here, not in the child. */
  if (host_kvm_gid != (gid_t)-1) {
    size_t count = 0, kept = 0;
    while (environ[count]) count++;
    copy = malloc((count + 2) * sizeof(*copy));
    if (!copy) return -1;
    for (size_t i = 0; i < count; i++)
      if (strncmp(environ[i], variable, sizeof(variable) - 1) != 0)
        copy[kept++] = environ[i];
    snprintf(kvm, sizeof(kvm), "%s%u", variable, (unsigned)host_kvm_gid);
    copy[kept++] = kvm;
    copy[kept] = NULL;
    envp = copy;
  }
  char *const argv[] = { (char *)program, (char *)plan, NULL };
  long max_fd = builder_max_fd();
  int report[2];
  message[0] = '\0';
  if (pipe2(report, O_CLOEXEC) < 0) { free(copy); return -1; }
  int pid = fork();
  if (pid < 0) {
    close(report[0]);
    close(report[1]);
    free(copy);
    return -1;
  }
  if (pid == 0) {
    /* Do not run Haskell between fork and exec.  Only this tiny C shim runs. */
    if (setpgid(0, 0) < 0) fail_child(report[1], step_setsid);
    if (dup2(log_fd, STDOUT_FILENO) < 0) fail_child(report[1], step_stdout);
    if (dup2(log_fd, STDERR_FILENO) < 0) fail_child(report[1], step_stderr);
    close_builder_fds_but(report[1], max_fd);
    builder_file_limit();
    builder_signals();
    execve(program, argv, envp);
    fail_child(report[1], step_exec);
  }
  close(report[1]);
  free(copy);
  group_of_its_own(pid);
  *pid_out = pid;
  int step;
  if (!read_child_failure(report[0], program, NULL, message, message_size,
                          &step))
    return 0;
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) { }
  return 1;
}

/* The last of the actions for a program that the daemon starts: it is to have
   the standard three descriptors, descriptor 4 where KEEPS_4 says that one is
   made for it, and nothing else, marked close-on-exec or not.  Libraries and
   the runtime make descriptors without the mark. */
static int close_the_others(posix_spawn_file_actions_t *actions, int keeps_4)
{
  int result = 0;
  if (keeps_4) {
    /* Descriptor 3 by itself: opened first, as the Hurd does not close one
       that is not open. */
    if ((result = posix_spawn_file_actions_adddup2(actions, STDIN_FILENO, 3)) != 0 ||
        (result = posix_spawn_file_actions_addclose(actions, 3)) != 0)
      return result;
  }
  return posix_spawn_file_actions_addclosefrom_np(actions, keeps_4 ? 5 : 3);
}

int goonix_spawn_helper(const char *program, const char *argument,
                        int input_fd, int output_fd, int reply_fd,
                        const char *options, int *pid_out)
{
  posix_spawn_file_actions_t actions;
  int result = posix_spawn_file_actions_init(&actions);
  if (result != 0) { errno = result; return -1; }
  if ((result = posix_spawn_file_actions_adddup2(&actions, input_fd, STDIN_FILENO)) != 0 ||
      (result = posix_spawn_file_actions_adddup2(&actions, output_fd, STDOUT_FILENO)) != 0 ||
      (result = posix_spawn_file_actions_adddup2(&actions, output_fd, STDERR_FILENO)) != 0 ||
      (reply_fd >= 0 && (result = posix_spawn_file_actions_adddup2(&actions, reply_fd, 4)) != 0) ||
      (result = close_the_others(&actions, reply_fd >= 0)) != 0) {
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  char *const argv[] = {(char *)program, (char *)"substitute", (char *)argument, NULL};
  size_t count = 0;
  while (environ[count]) count++;
  char **child_environment = calloc(count + 2, sizeof(char *));
  if (!child_environment) { errno = ENOMEM; return -1; }
  size_t index = 0;
  for (size_t i = 0; i < count; i++) {
    if (strncmp(environ[i], "_NIX_OPTIONS=", 13) != 0) child_environment[index++] = environ[i];
  }
  size_t option_length = strlen(options);
  char *option = malloc(option_length + 14);
  if (!option) { free(child_environment); errno = ENOMEM; return -1; }
  memcpy(option, "_NIX_OPTIONS=", 13);
  memcpy(option + 13, options, option_length + 1);
  child_environment[index++] = option;
  child_environment[index] = NULL;
  pid_t pid;
  result = posix_spawn(&pid, program, &actions, NULL, argv, child_environment);
  free(option);
  free(child_environment);
  posix_spawn_file_actions_destroy(&actions);
  if (result != 0) { errno = result; return -1; }
  *pid_out = (int)pid;
  return 0;
}

int goonix_spawn_offload(const char *program, int input_fd, int output_fd,
                         int builder_fd, const char *system, const char *silent,
                         const char *trace, const char *timeout, int *pid_out)
{
  /* Do not run C library code between fork and exec in the threaded RTS.
     posix_spawn performs the descriptor setup and changes directory for us. */
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  int result = posix_spawn_file_actions_init(&actions);
  if (result != 0) { errno = result; return -1; }
  if ((result = posix_spawn_file_actions_adddup2(&actions, input_fd, STDIN_FILENO)) != 0 ||
      (result = posix_spawn_file_actions_adddup2(&actions, output_fd, STDOUT_FILENO)) != 0 ||
      (result = posix_spawn_file_actions_adddup2(&actions, output_fd, STDERR_FILENO)) != 0 ||
      (result = posix_spawn_file_actions_adddup2(&actions, builder_fd, 4)) != 0 ||
      (result = close_the_others(&actions, 1)) != 0
#if !defined(__GNU__)
      /* glibc only: the offload child starts in "/" on Linux; on the Hurd
         posix_spawn has no addchdir, and the inherited directory is fine
         (the helper takes absolute paths). */
      || (result = posix_spawn_file_actions_addchdir_np(&actions, "/")) != 0
#endif
      ) {
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  result = posix_spawnattr_init(&attributes);
  if (result != 0) {
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  if ((result = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP)) != 0 ||
      (result = posix_spawnattr_setpgroup(&attributes, 0)) != 0) {
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  char *const argv[] = {(char *)program, (char *)"offload", (char *)system,
    (char *)silent, (char *)trace, (char *)timeout, NULL};
  pid_t pid;
  result = posix_spawn(&pid, program, &actions, &attributes, argv, environ);
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
  if (result != 0) { errno = result; return -1; }
  *pid_out = (int)pid;
  return 0;
}

int goonix_spawn_discover(const char *program, int *pid_out)
{
  /* --discover is a fire-and-forget helper started before serving clients. */
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  int result = posix_spawn_file_actions_init(&actions);
  if (result != 0) { errno = result; return -1; }
  if ((result = close_the_others(&actions, 0)) != 0 ||
      (result = posix_spawnattr_init(&attributes)) != 0) {
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  if ((result = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP)) != 0 ||
      (result = posix_spawnattr_setpgroup(&attributes, 0)) != 0) {
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    errno = result;
    return -1;
  }
  char *const argv[] = {(char *)program, (char *)"discover", NULL};
  pid_t pid;
  result = posix_spawn(&pid, program, &actions, &attributes, argv, environ);
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
  if (result != 0) { errno = result; return -1; }
  *pid_out = (int)pid;
  return 0;
}

/* goonix: launch the deep CA scan helper with no daemon privileges.  The child
   gets a new session, /dev/null on stdin, the output pipe on stdout+stderr, an
   empty environment, and (when the daemon is root) the build user's uid/gid.
   An unprivileged daemon cannot assume the build user's identity and must not
   pretend to have dropped privileges.  Returns the pid; the caller polls the
   output pipe and waits.  Mirrors nix/libstore/deep-scan.cc runDeepScanHelper. */
int goonix_spawn_deep_scan(const char *helper, const char *tree,
                           char *const tokens[], int token_count,
                           int output_fd, uid_t build_uid, gid_t build_gid,
                           int *pid_out)
{
  long max_fd = builder_max_fd();
  int nullfd = open("/dev/null", O_RDWR);
  if (nullfd < 0) return -1;
  pid_t pid = fork();
  if (pid < 0) { close(nullfd); return -1; }
  if (pid == 0) {
    /* Only this tiny C shim runs between fork and exec, never Haskell. */
    if (setsid() < 0) _exit(2);
    if (dup2(nullfd, STDIN_FILENO) < 0 ||
        dup2(output_fd, STDOUT_FILENO) < 0 ||
        dup2(output_fd, STDERR_FILENO) < 0)
      _exit(2);
    close_builder_fds_but(-1, max_fd);
    builder_file_limit();
    if (geteuid() == 0) {
      if (build_uid == (uid_t)-1 || build_gid == (gid_t)-1 || build_uid == 0)
        _exit(2);
      if (setgroups(0, NULL) != 0 || setgid(build_gid) != 0 || setuid(build_uid) != 0)
        _exit(2);
      if (geteuid() == 0) _exit(2);
    } else if (build_uid != (uid_t)-1 && build_uid != geteuid()) {
      _exit(2);
    }
    char **argv = calloc((size_t)token_count + 3, sizeof(char *));
    if (!argv) _exit(2);
    argv[0] = (char *)helper;
    argv[1] = (char *)tree;
    for (int i = 0; i < token_count; i++) argv[i + 2] = tokens[i];
    argv[token_count + 2] = NULL;
    char *empty_env[] = {NULL};
    execve(helper, argv, empty_env);
    _exit(errno == ENOENT ? 127 : 126);
  }
  close(nullfd);
  *pid_out = (int)pid;
  return 0;
}

/* goonix: spawn a builtin builder (guix perform-download) as the leased build
   user, outside the chroot.  C++ runs builtins outside the chroot but "under a
   separate build user, though" (build.cc:2555-2558): the child drops to the
   build user before execBuilderOrBuiltin.  A root daemon that ran the builtin
   as root would be refused by perform-download ("refusing to run with elevated
   privileges").  The drop order matches C++ setIDsAction (spawn.cc):
   setgroups, then setgid, then setuid, each verified.  Only this tiny C shim
   runs between fork and exec; no Haskell (threaded RTS).  When drop_ids is 0
   (no build user, unprivileged daemon) the child keeps the daemon's identity,
   as C++ does when build-users-group is empty.

   0: the child runs, or it could not execute the program and MESSAGE holds the
   line for its log, after which it exits with status 1 as a C++ child whose
   exec phase failed does.  1: it failed before exec and MESSAGE says why.
   -1: no child.

   STORE is the store directory for a derivation's builder, NULL for the
   program of a builtin one.  As in C++ execBuilderOrBuiltin, a builder's name
   is canonicalised, the result must be in the store, and that is what is
   executed. */
int goonix_spawn_builtin(const char *program, const char *store,
                         char *const argv[], char *const envp[],
                         const char *work_dir,
                         int log_fd, int drop_ids,
                         uid_t uid, gid_t gid, const gid_t *groups, int ngroups,
                         int *pid_out, char *message, size_t message_size)
{
  long max_fd = builder_max_fd();
  int report[2];
  message[0] = '\0';
  /* Decided here, as realpath is not for the child; the child reports it at
     the point where C++ would. */
  char *canonical = NULL;
  int refusal = -1, refusal_error = 0;
  if (store) {
    size_t length = strlen(store);
    if (program[0] != '/')
      refusal = step_relative;
    else if (!(canonical = realpath(program, NULL))) {
      refusal = step_lstat;
      refusal_error = errno;
    } else if (strncmp(canonical, store, length) != 0 ||
               canonical[length] != '/' || canonical[length + 1] == '\0')
      refusal = step_outside;
  }
  if (pipe2(report, O_CLOEXEC) < 0) {
    free(canonical);
    return -1;
  }
  pid_t pid = fork();
  if (pid < 0) {
    close(report[0]);
    close(report[1]);
    free(canonical);
    return -1;
  }
  if (pid == 0) {
    struct stat status;
    if (setpgid(0, 0) < 0) fail_child(report[1], step_setsid);
    if (dup2(log_fd, STDOUT_FILENO) < 0) fail_child(report[1], step_stdout);
    if (dup2(log_fd, STDERR_FILENO) < 0) fail_child(report[1], step_stderr);
    close_builder_fds_but(report[1], max_fd);
    builder_file_limit();
    if (work_dir && chdir(work_dir) < 0) fail_child(report[1], step_chdir);
    if (drop_ids) {
      if (setgroups((size_t)ngroups, groups) < 0)
        fail_child(report[1], step_groups);
      if (setgid(gid) < 0 || getgid() != gid || getegid() != gid)
        fail_child(report[1], step_gid);
      if (setuid(uid) < 0 || getuid() != uid || geteuid() != uid)
        fail_child(report[1], step_uid);
    }
    builder_signals();
    if (refusal >= 0) {
      errno = refusal_error;
      fail_child(report[1], refusal);
    }
    const char *executable = canonical ? canonical : program;
    /* C++ canonicalises the builder before it executes it, and so words a
       builder that is not there. */
    if (stat(executable, &status) < 0) fail_child(report[1], step_lstat);
    execve(executable, argv, envp);
    fail_child(report[1], step_exec);
  }
  close(report[1]);
  group_of_its_own(pid);
  *pid_out = (int)pid;
  int step;
  /* C++ names the canonical file where it has one. */
  int failed = read_child_failure(report[0], canonical ? canonical : program,
                                  work_dir, message, message_size, &step);
  free(canonical);
  if (!failed) return 0;
  if (step == step_lstat || step == step_exec || step == step_relative ||
      step == step_outside)
    return 0;
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) { }
  return 1;
}
