/* Count calls by the private test daemon without flushing the host's
   filesystems.  Its builders and helper processes run as usual. */
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

static int marker;

__attribute__((constructor)) static void
setup(void)
{
  unsetenv("LD_PRELOAD");
  marker = open(getenv("GOONIX_TEST_SYNC"), O_WRONLY | O_APPEND | O_CLOEXEC);
  if (marker == -1)
    _exit(1);
  unsetenv("GOONIX_TEST_SYNC");
}

void
sync(void)
{
  if (write(marker, "x", 1) != 1)
    _exit(1);
}
