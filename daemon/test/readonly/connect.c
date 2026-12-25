/* The client's side of a Unix-domain socket, for the probe which writes the
   daemon's protocol itself: the compiler's own packages have no sockets. */
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

/* A descriptor connected to PATH, or -1.  */
int goonix_probe_connect(const char *path) {
  struct sockaddr_un address;
  if (strlen(path) >= sizeof address.sun_path) return -1;
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  memset(&address, 0, sizeof address);
  address.sun_family = AF_UNIX;
  strcpy(address.sun_path, path);
  if (connect(fd, (struct sockaddr *)&address, sizeof address) < 0) {
    close(fd);
    return -1;
  }
  return fd;
}
