/* A process whose first thread has ended while another runs is still one of
   the builder's: ending its group ends it.  */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

int goonix_end_group(pid_t group, int seconds, char *diag, size_t diag_len);

static void *stay(void *unused) {
  (void) unused;
  sleep(60);
  return NULL;
}

int main(void) {
  int ready[2];
  if (pipe(ready) < 0) return 2;
  pid_t child = fork();
  if (child < 0) return 2;
  if (child == 0) {
    pthread_t thread;
    close(ready[0]);
    if (setpgid(0, 0) < 0 || pthread_create(&thread, NULL, stay, NULL) != 0
        || write(ready[1], "x", 1) != 1)
      _exit(2);
    pthread_exit(NULL);
  }
  close(ready[1]);
  char byte;
  if (read(ready[0], &byte, 1) != 1) return 2;
  usleep(200000);                       /* for the first thread to end */
  char diag[256] = "";
  if (goonix_end_group(child, 10, diag, sizeof diag) != 0) {
    fprintf(stderr, "FAIL: %s\n", diag);
    return 1;
  }
  int status;
  for (int i = 0; i < 100; i++) {
    if (waitpid(child, &status, WNOHANG) == child) {
      puts("END_GROUP_PASS: a process is ended while a thread of it runs");
      return 0;
    }
    usleep(50000);
  }
  kill(-child, SIGKILL);
  fputs("FAIL: the process with a thread left was not ended\n", stderr);
  return 1;
}
