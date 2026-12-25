/* Processes which cannot be looked for, for want of descriptors, are not
   taken to be gone.  See processes-unseen.sh. */
#define _GNU_SOURCE
#include <sys/resource.h>
#include "helpers.c"

/* What live_processes says of this process's own group while only the
   descriptors below ALLOWED can be had. */
static int look(rlim_t allowed, char *ids, size_t ids_len)
{
  struct rlimit old, low;
  if (getrlimit(RLIMIT_NOFILE, &old) < 0) return -2;
  low = old;
  low.rlim_cur = allowed;
  if (setrlimit(RLIMIT_NOFILE, &low) < 0) return -2;
  int found = live_processes(0, getpgrp(), ids, ids_len);
  setrlimit(RLIMIT_NOFILE, &old);
  return found;
}

int main(void)
{
  int failures = 0;
  /* Only the standard descriptors are open below. */
  for (int fd = 3; fd < 64; fd++) close(fd);
  /* 3: /proc cannot be listed.  4: it can, and no process can be read. */
  static const struct { rlim_t allowed; const char *what; } cases[] = {
    { 64, "with room" },
    { 3, "with no descriptor left to list /proc" },
    { 4, "with none left to read a process" },
  };
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    char ids[256] = "";
    int found = look(cases[i].allowed, ids, sizeof(ids));
    printf("  %s: %d left (%s)\n", cases[i].what, found, ids);
    int ok = found > 0;
    printf("%s this process is not taken to be gone %s\n",
           ok ? "PASS" : "FAIL", cases[i].what);
    if (!ok) failures++;
  }
  return failures != 0;
}
