/* On the Hurd exec does not carry the caller's descriptor limit across.
   Apply it in the daemon, leaving its launcher and builders alone. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

__attribute__((constructor)) static void
limit_daemon(int argc, char **argv)
{
  struct rlimit limit = {64, 64};
  if (!argc || !strstr(argv[0], "guix-daemon")) return;
  unsetenv("LD_PRELOAD");
  unsetenv("GOONIX_TEST_NOFILE");
  if (setrlimit(RLIMIT_NOFILE, &limit) || getrlimit(RLIMIT_NOFILE, &limit)
      || limit.rlim_cur != 64 || limit.rlim_max != 64)
    _exit(1);
  fputs("test-nofile: the daemon starts with: soft 64, hard 64\n", stderr);
}
