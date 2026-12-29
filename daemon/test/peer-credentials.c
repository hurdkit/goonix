/* Probe the socket server, including on systems with older headers.
   With the argument `pid': does it also know the number of the process? */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

int main(int argc, char **argv)
{
  int pair[2];
  unsigned char credentials[256];
  socklen_t size = sizeof credentials;
#ifndef SO_PEERCRED
  /* Try the system's option number when the headers have no definition.
     A native definition always takes precedence. */
#ifdef __GNU__
#define SO_PEERCRED 0x1022
#else
#define SO_PEERCRED 17
#endif
#endif
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0) {
    perror("socketpair");
    return 1;
  }
  if (!getsockopt(pair[0], SOL_SOCKET, SO_PEERCRED, credentials, &size)) {
    int pid; /* struct ucred begins with it. */
    memcpy(&pid, credentials, sizeof pid);
    if (argc > 1 && !strcmp(argv[1], "pid") && pid <= 0) {
      puts("SKIP: the process of a peer is not known");
      return 77;
    }
    return 0;
  }
#ifndef __linux__
  if (errno == ENOPROTOOPT) {
    puts("SKIP: no peer credentials");
    return 77;
  }
#endif
  perror("getsockopt SO_PEERCRED");
  return 1;
}
