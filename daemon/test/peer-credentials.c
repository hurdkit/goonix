/* Probe the socket server, including on systems with older headers. */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>

int main(void)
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
  if (!getsockopt(pair[0], SOL_SOCKET, SO_PEERCRED, credentials, &size))
    return 0;
#ifndef __linux__
  if (errno == ENOPROTOOPT) {
    puts("SKIP: no peer credentials");
    return 77;
  }
#endif
  perror("getsockopt SO_PEERCRED");
  return 1;
}
