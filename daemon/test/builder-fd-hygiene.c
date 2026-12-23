/* A spawned builder must not inherit an unrelated build's log pipe.
   Run against the real daemon C spawn shim; no daemon or Guix client needed. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <poll.h>

int goonix_spawn_builtin(const char *program, const char *store,
                         char *const argv[],
                         char *const envp[], const char *work_dir,
                         int log_fd, int drop_ids,
                         uid_t uid, gid_t gid, const gid_t *groups, int ngroups,
                         int *pid_out, char *message, size_t message_size);

static void fail(const char *what) {
  fprintf(stderr, "BUILDER_FD_HYGIENE_FAIL: %s: %s\n", what, strerror(errno));
  exit(1);
}

int main(void) {
  int unrelated[2];
  int logpipe[2];
  if (pipe(unrelated) < 0 || pipe(logpipe) < 0) fail("pipe");
  char fd_env[64];
  snprintf(fd_env, sizeof fd_env, "UNRELATED_FD=%d", unrelated[1]);
  char *const envp[] = {fd_env, NULL};
  char *const argv[] = {
    (char *)"/bin/sh", (char *)"-c",
    (char *)"if test -e /proc/self/fd/$UNRELATED_FD; then exit 23; fi; exit 0",
    NULL
  };
  pid_t pid;
  char message[512];
  if (goonix_spawn_builtin("/bin/sh", NULL, argv, envp, NULL, logpipe[1], 0,
                           0, 0, NULL, 0, &pid, message,
                           sizeof message) != 0) fail("spawn");
  close(logpipe[1]);
  int status;
  if (waitpid(pid, &status, 0) != pid) fail("waitpid");
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
    fprintf(stderr, "BUILDER_FD_HYGIENE_FAIL: unrelated writer fd %d was inherited (status=%d)\n",
            unrelated[1], status);
    close(unrelated[0]);
    close(unrelated[1]);
    close(logpipe[0]);
    return 1;
  }
  /* Do not turn a stuck EOF read into an ambiguous alarm message. */
  close(unrelated[0]);
  close(unrelated[1]);
  struct pollfd input = { .fd = logpipe[0], .events = POLLIN };
  int ready = poll(&input, 1, 10000);
  if (ready < 0) fail("poll log pipe");
  if (ready == 0) {
    fputs("BUILDER_FD_HYGIENE_FAIL: log pipe did not reach EOF after builder exit\n", stderr);
    return 1;
  }
  char byte;
  ssize_t n = read(logpipe[0], &byte, 1);
  if (n < 0) fail("read log pipe");
  if (n != 0) fail("builder log pipe did not reach EOF");
  close(logpipe[0]);
  puts("BUILDER_FD_HYGIENE_PASS: unrelated writer is closed and log reaches EOF");
  return 0;
}
