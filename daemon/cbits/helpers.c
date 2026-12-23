/* goonix: descriptor wiring for exec-only helper processes. */
#define _GNU_SOURCE
#include <spawn.h>
#include <sys/wait.h>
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

/* C++ closeMostFDs (nix/libutil/util.cc).  Builders may be spawned by
   different Haskell threads while another build owns its log pipe.  An
   unrelated inherited writer prevents EOF after this builder is reaped. */
static void close_builder_fds(void)
{
#ifdef __linux__
#ifdef SYS_close_range
  if (syscall(SYS_close_range, 3U, ~0U, 0) == 0) return;
#endif
#endif
  long max_fd = sysconf(_SC_OPEN_MAX);
  if (max_fd < 0) max_fd = 1024;
  for (long fd = STDERR_FILENO + 1; fd < max_fd; fd++) close((int)fd);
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

/* Read /proc/PID/stat into BUFFER, of SIZE bytes; -1 when it cannot be. */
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
  return length > 0 ? 0 : -1;
}

#ifdef __linux__
/* Does process PID have UID as its real, effective or saved user id? */
static int process_of_user(const char *pid, uid_t uid)
{
  char path[288], line[256];
  snprintf(path, sizeof(path), "/proc/%s/status", pid);
  FILE *status = fopen(path, "re");
  if (status == NULL) return 0;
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

/* The number of processes that have not ended among those of user UID, or,
   when UID is 0, of process group GROUP; -1 when /proc cannot be listed.  IDS,
   of IDS_LEN bytes, gets their ids, as far as it holds them. */
static int live_processes(uid_t uid, pid_t group, char *ids, size_t ids_len)
{
  DIR *proc = opendir("/proc");
  if (proc == NULL) return -1;
  int found = 0;
  size_t used = 0;
  struct dirent *entry;
  char buffer[4096];
  if (ids_len > 0) ids[0] = '\0';
  while ((entry = readdir(proc)) != NULL) {
    char *end;
    long pid = strtol(entry->d_name, &end, 10);
    if (end == entry->d_name || *end != '\0' || pid <= 1) continue;
    if (read_process_stat(entry->d_name, buffer, sizeof(buffer)) < 0)
      continue;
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
    if (!(uid == 0 ? its_group == group : process_of_user(entry->d_name, uid)))
      continue;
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
   The child exits 127 when setuid fails, 126 when kill fails with an errno
   other than ESRCH/EINTR.  Returns 0; 1 when a signal ended the child, which
   a process of that user can send it, so that it is to be tried again; -1
   with the reason in DIAG, in the C++ form (nix/libutil/util.cc killUser /
   statusToString), for those, a waitpid failure and a fork failure. */
static int signal_user(uid_t uid, char *diag, size_t diag_len)
{
  pid_t child = fork();
  if (child < 0) {
    if (diag) snprintf(diag, diag_len, "fork: %s", strerror(errno));
    return -1;
  }
  if (child == 0) {
    if (setuid(uid) < 0) _exit(127);
    while (kill(-1, SIGKILL) < 0) {
      if (errno == ESRCH) _exit(0);
      if (errno != EINTR) _exit(126);
    }
    _exit(0);
  }
  int status;
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) {
      if (diag) snprintf(diag, diag_len, "waitpid: %s", strerror(errno));
      return -1;
    }
  }
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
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

/* 1 when the child PID has ended, 0 while it runs; it stays to be reaped, so
   that its number, and its group's, are nobody else's.  -1 on an error. */
int goonix_has_ended(pid_t pid)
{
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG) < 0)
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
  siginfo_t info;
  while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) < 0) {
    if (errno != EINTR) return -1;
  }
  return 0;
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

int goonix_spawn_sandbox(const char *program, const char *plan,
                        int log_fd, gid_t host_kvm_gid, int *pid_out)
{
  int pid = fork();
  if (pid < 0) return -1;
  if (pid == 0) {
    /* Do not run Haskell between fork and exec.  Only this tiny C shim runs.
       This value belongs to the sandbox's parent map writer, not the builder
       environment: the plan parser reads it before replacing the environment. */
    if (host_kvm_gid != (gid_t)-1) {
      char text[64];
      int n = snprintf(text, sizeof(text), "%u", (unsigned)host_kvm_gid);
      if (n <= 0 || n >= (int)sizeof(text)) _exit(127);
      if (setenv("GOONIX_HOST_KVM_GID", text, 1) < 0) _exit(127);
    }
    if (setpgid(0, 0) < 0) _exit(127);
    if (dup2(log_fd, STDOUT_FILENO) < 0 || dup2(log_fd, STDERR_FILENO) < 0)
      _exit(127);
    close_builder_fds();
    builder_signals();
    execl(program, program, plan, (char *)NULL);
    _exit(127);
  }
  group_of_its_own(pid);
  *pid_out = pid;
  return 0;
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
      (result = posix_spawn_file_actions_addclose(&actions, input_fd)) != 0 ||
      (result = posix_spawn_file_actions_addclose(&actions, output_fd)) != 0 ||
      (reply_fd >= 0 && (result = posix_spawn_file_actions_addclose(&actions, reply_fd)) != 0)) {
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
      (result = posix_spawn_file_actions_addclose(&actions, input_fd)) != 0 ||
      (result = posix_spawn_file_actions_addclose(&actions, output_fd)) != 0 ||
      (result = posix_spawn_file_actions_addclose(&actions, builder_fd)) != 0 ||
      (result = posix_spawn_file_actions_addchdir_np(&actions, "/")) != 0) {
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
  posix_spawnattr_t attributes;
  int result = posix_spawnattr_init(&attributes);
  if (result != 0) { errno = result; return -1; }
  if ((result = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP)) != 0 ||
      (result = posix_spawnattr_setpgroup(&attributes, 0)) != 0) {
    posix_spawnattr_destroy(&attributes);
    errno = result;
    return -1;
  }
  char *const argv[] = {(char *)program, (char *)"discover", NULL};
  pid_t pid;
  result = posix_spawn(&pid, program, NULL, &attributes, argv, environ);
  posix_spawnattr_destroy(&attributes);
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
    if (nullfd > STDERR_FILENO) close(nullfd);
    if (output_fd > STDERR_FILENO) close(output_fd);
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
   as C++ does when build-users-group is empty. */
int goonix_spawn_builtin(const char *program, char *const argv[],
                         char *const envp[], const char *work_dir,
                         int log_fd, int drop_ids,
                         uid_t uid, gid_t gid, const gid_t *groups, int ngroups,
                         int *pid_out)
{
  pid_t pid = fork();
  if (pid < 0) return -1;
  if (pid == 0) {
    if (setpgid(0, 0) < 0) _exit(127);
    if (dup2(log_fd, STDOUT_FILENO) < 0 || dup2(log_fd, STDERR_FILENO) < 0)
      _exit(127);
    close_builder_fds();
    if (work_dir && chdir(work_dir) < 0) _exit(127);
    if (drop_ids) {
      if (setgroups((size_t)ngroups, groups) < 0) _exit(126);
      if (setgid(gid) < 0 || getgid() != gid || getegid() != gid) _exit(126);
      if (setuid(uid) < 0 || getuid() != uid || geteuid() != uid) _exit(126);
    }
    builder_signals();
    execve(program, argv, envp);
    _exit(127);
  }
  group_of_its_own(pid);
  *pid_out = (int)pid;
  return 0;
}
