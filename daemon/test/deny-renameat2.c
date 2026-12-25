/* Run a program with renameat2 failing with ENOSYS, as where the system cannot
   exchange two names. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc < 2) return 2;
#if defined(__linux__) && defined(__NR_renameat2)
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0) {
    perror("PR_SET_NO_NEW_PRIVS");
    return 1;
  }
  struct sock_filter instructions[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_renameat2, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog program = {
    .len = (unsigned short)(sizeof instructions / sizeof instructions[0]),
    .filter = instructions,
  };
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) < 0) {
    perror("PR_SET_SECCOMP");
    return 1;
  }
#else
  fputs("renameat2 seccomp filter is unavailable on this platform\n", stderr);
  return 77;
#endif
  execv(argv[1], &argv[1]);
  perror("execv");
  return 1;
}
