/* A builder is in a process group of its own when its spawn returns, so that
   a builder that is ended right after its start is found; one that has no
   group is ended by its own number.  The child is held before it does
   anything, which is the window in which it has not made its group.  */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int goonix_spawn_builtin(const char *program, const char *store,
                         char *const argv[], char *const envp[],
                         const char *work_dir, int log_fd, int drop_ids,
                         uid_t uid, gid_t gid, const gid_t *groups, int ngroups,
                         int *pid_out, char *message, size_t message_size);
int goonix_spawn_sandbox(const char *program, const char *plan,
                         int log_fd, gid_t host_kvm_gid, int *pid_out,
                         char *message, size_t message_size);

/* What was done without this function: the group alone.  */
__attribute__((weak)) int goonix_kill_builder(pid_t pid)
{
  return kill(-pid, SIGKILL) < 0 && errno != ESRCH ? -1 : 0;
}

static void held(void) { sleep(1); }

static int fail(const char *what) {
  fprintf(stderr, "FAIL: %s\n", what);
  return 1;
}

/* 1 when the child PID ends within three seconds; it is reaped, or ended. */
static int ends(pid_t pid) {
  for (int i = 0; i < 60; i++) {
    int status;
    if (waitpid(pid, &status, WNOHANG) == pid) return 1;
    usleep(50000);
  }
  kill(pid, SIGKILL);
  waitpid(pid, NULL, 0);
  return 0;
}

int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "wait") == 0) {
    sleep(60);
    return 0;
  }
  int log = open("/dev/null", O_WRONLY);
  if (log < 0 || pthread_atfork(NULL, NULL, held) != 0) return 2;
  char *arguments[] = {argv[0], "wait", NULL};
  char *environment[] = {NULL};
  char message[512];
  int builder, sandbox, failed = 0;
  if (goonix_spawn_builtin(argv[0], NULL, arguments, environment, NULL, log, 0,
                           0, 0, NULL, 0, &builder, message,
                           sizeof(message)) != 0)
    return 2;
  if (kill(-builder, 0) != 0)
    failed = fail("a builder has no group when its spawn returns");
  if (goonix_kill_builder(builder) != 0 || !ends(builder))
    failed = fail("a builder ended at once runs on");
  if (goonix_spawn_sandbox(argv[0], "wait", log, (gid_t) -1, &sandbox, message,
                           sizeof(message)) != 0)
    return 2;
  if (kill(-sandbox, 0) != 0)
    failed = fail("a sandbox has no group when its spawn returns");
  if (goonix_kill_builder(sandbox) != 0 || !ends(sandbox))
    failed = fail("a sandbox ended at once runs on");
  pid_t plain = fork();
  if (plain < 0) return 2;
  if (plain == 0) {
    pause();
    _exit(0);
  }
  if (goonix_kill_builder(plain) != 0 || !ends(plain))
    failed = fail("a child without a group runs on");
  if (!failed)
    puts("SPAWN_GROUP_PASS: a builder's group is there when its spawn returns");
  return failed;
}
