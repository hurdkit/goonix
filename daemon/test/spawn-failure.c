/* What fails between fork and exec of a builder reaches the daemon as C++'s
   line, "while setting up the child process: in phase ...".  Run against the
   daemon's C spawn shim; no daemon or Guix client is needed. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

int goonix_spawn_builtin(const char *program, const char *store,
                         char *const argv[], char *const envp[],
                         const char *work_dir,
                         int log_fd, int drop_ids,
                         uid_t uid, gid_t gid, const gid_t *groups, int ngroups,
                         int *pid_out, char *message, size_t message_size);
int goonix_spawn_sandbox(const char *program, const char *plan,
                         int log_fd, gid_t host_kvm_gid, int *pid_out,
                         char *message, size_t message_size);

static int failures;

static void expect(const char *name, int result, int wanted_result,
                   const char *message, const char *wanted, int pid,
                   int wanted_status)
{
  int ok = result == wanted_result && strcmp(message, wanted) == 0;
  int status = 0, code = -1;
  /* A child that the shim left runs to its end; one it reaped is gone. */
  if (result == 0) {
    if (waitpid(pid, &status, 0) != pid) ok = 0;
    else code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    if (code != wanted_status) ok = 0;
  }
  printf("%s: %s\n", name, ok ? "pass" : "FAIL");
  if (!ok) {
    printf("  result %d (wanted %d), exit %d (wanted %d)\n  message %s  wanted %s\n",
           result, wanted_result, code, wanted_status, message, wanted);
    failures++;
  }
}

int main(void)
{
  int log_fd = open("/dev/null", O_WRONLY);
  if (log_fd < 0) { perror("/dev/null"); return 1; }
  char *const argv[] = { (char *)"sh", (char *)"-c", (char *)"exit 7", NULL };
  char *const envp[] = { NULL };
  char plain[] = "/tmp/goonix-spawn-failure.XXXXXX";
  int plain_fd = mkstemp(plain);
  if (plain_fd < 0) { perror("mkstemp"); return 1; }
  close(plain_fd);
  char message[1024], wanted[1024];
  int pid = 0, result;

  result = goonix_spawn_builtin("/bin/sh", NULL, argv, envp, NULL, log_fd, 0, 0, 0,
                                NULL, 0, &pid, message, sizeof message);
  expect("a builder that starts", result, 0, message, "", pid, 7);

  result = goonix_spawn_builtin("/nonexistent/builder", NULL, argv, envp, NULL,
                                log_fd, 0, 0, 0, NULL, 0, &pid, message,
                                sizeof message);
  expect("a missing builder", result, 0, message,
         "while setting up the child process: in phase exec: getting status of "
         "`/nonexistent/builder': No such file or directory\n", pid, 1);

  result = goonix_spawn_builtin(plain, NULL, argv, envp, NULL, log_fd, 0, 0, 0,
                                NULL, 0, &pid, message, sizeof message);
  snprintf(wanted, sizeof wanted,
           "while setting up the child process: in phase exec: executing "
           "`%s': Permission denied\n", plain);
  expect("a builder that cannot be executed", result, 0, message, wanted, pid,
         1);

  result = goonix_spawn_builtin("/bin/sh", NULL, argv, envp, "/nonexistent/build",
                                log_fd, 0, 0, 0, NULL, 0, &pid, message,
                                sizeof message);
  expect("a missing build directory", result, 1, message,
         "while setting up the child process: in phase chdir: changing into "
         "`/nonexistent/build': No such file or directory\n", pid, -1);

  if (getuid() != 0) {
    result = goonix_spawn_builtin("/bin/sh", NULL, argv, envp, NULL, log_fd, 1, 0, 0,
                                  NULL, 0, &pid, message, sizeof message);
    expect("a build user that cannot be taken", result, 1, message,
#ifdef __GNU__
           /* Dropping the supplementary groups succeeds here. The next
              operation, taking gid zero, must still be refused. */
           "while setting up the child process: in phase setIDs: setgid failed: "
#else
           "while setting up the child process: in phase setIDs: cannot set "
           "supplementary groups: "
#endif
           "Operation not permitted\n", pid, -1);
  } else
    puts("a build user that cannot be taken: SKIP (run as root)");

  /* With a store, the builder is canonicalised and must be in it. */
  char made[] = "/tmp/goonix-spawn-store.XXXXXX";
  if (!mkdtemp(made)) { perror("mkdtemp"); return 1; }
  char *store = realpath(made, NULL);
  if (!store) { perror("realpath"); return 1; }
  char script[512], inside[512], outside[512];
  snprintf(script, sizeof script, "%s/script", store);
  snprintf(inside, sizeof inside, "%s/inside", store);
  snprintf(outside, sizeof outside, "%s/outside", store);
  FILE *file = fopen(script, "w");
  if (!file || fputs("#!/bin/sh\nexit 7\n", file) == EOF || fclose(file) != 0 ||
      chmod(script, 0755) != 0 || symlink("script", inside) != 0 ||
      symlink("/dev/null", outside) != 0) {
    perror("store"); return 1;
  }
  char *const run[] = { (char *)"builder", NULL };

  result = goonix_spawn_builtin(inside, store, run, envp, NULL, log_fd, 0, 0,
                                0, NULL, 0, &pid, message, sizeof message);
  expect("a builder linked to another file of the store", result, 0, message,
         "", pid, 7);

  result = goonix_spawn_builtin(outside, store, run, envp, NULL, log_fd, 0, 0,
                                0, NULL, 0, &pid, message, sizeof message);
  expect("a builder outside the store", result, 0, message,
         "while setting up the child process: in phase exec: derivation "
         "builder `/dev/null' is outside the store\n", pid, 1);

  result = goonix_spawn_builtin("script", store, run, envp, store, log_fd, 0,
                                0, 0, NULL, 0, &pid, message, sizeof message);
  expect("a builder that is not an absolute name", result, 0, message,
         "while setting up the child process: in phase exec: not an absolute "
         "path: `script'\n", pid, 1);

  unlink(script);
  unlink(inside);
  unlink(outside);
  rmdir(store);
  free(store);

  result = goonix_spawn_sandbox("/nonexistent/guix-sandbox", "plan", log_fd,
                                (gid_t)-1, &pid, message, sizeof message);
  expect("a missing sandbox helper", result, 1, message,
         "while setting up the child process: in phase exec: executing "
         "`/nonexistent/guix-sandbox': No such file or directory\n", pid, -1);

  unlink(plain);
  if (failures) { printf("SPAWN_FAILURE_FAIL: %d\n", failures); return 1; }
  puts("SPAWN_FAILURE_PASS");
  return 0;
}
