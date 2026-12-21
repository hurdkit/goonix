/* Deterministic regression for goonix_restore_node's write loop in
 * daemon/cbits/files.c.
 *
 * The case: write() returning 0 for a nonempty request is zero progress.
 * errno is only meaningful after a negative return, so the old code
 *   if (n <= 0) { int saved = errno; close(fd); errno = saved; return -1; }
 * returned -1 carrying whatever errno the previous call left (EAGAIN, 0,
 * EINTR, ...).  The fix keeps a negative return's errno (EINTR still retried)
 * and maps n == 0 to EIO.
 *
 * write() is replaced with -Wl,--wrap=write so a scripted step can make the
 * shim's write return 0, -1/EINTR or -1/ENOSPC, or a partial count.  Partial
 * successes pass through to the real write so the bytes land on disk.  The
 * work directory is the caller's private mktemp directory (argv[1]); no file
 * name is predicted or shared across runs.
 *
 * Build: cc -O2 -Wall -Wextra -Wl,--wrap=write -o restore-zero-write-test \
 *          restore-zero-write-test.c daemon/cbits/files.c
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int goonix_restore_node(const char *path, int kind, int executable,
                               const unsigned char *data, uint64_t length);

extern ssize_t __real_write(int fd, const void *buf, size_t count);

struct step { ssize_t ret; int err; };
static struct step script[8];
static int nscript, pos;
static int armed;

/* __wrap_write is called from files.c; the step's errno is applied before
   returning, and a 0 step leaves errno exactly as set (the stale-errno case). */
ssize_t __wrap_write(int fd, const void *buf, size_t count) {
  if (!armed || pos >= nscript) return __real_write(fd, buf, count);
  struct step s = script[pos++];
  if (s.err) errno = s.err;
  if (s.ret > (ssize_t) count) s.ret = (ssize_t) count;
  if (s.ret > 0) return __real_write(fd, buf, (size_t) s.ret);
  return s.ret;
}

static void set_script(const struct step *steps, int n) {
  memcpy(script, steps, sizeof(*steps) * (size_t) n);
  nscript = n;
  pos = 0;
  armed = 1;
}

static int failures;
static const char *work;

static void check(const char *name, int cond, const char *want) {
  if (cond) printf("PASS restore-zero-write: %s\n", name);
  else { printf("FAIL restore-zero-write: %s: want %s\n", name, want); failures++; }
}

static int make_path(char *path, size_t n, const char *name) {
  int len = snprintf(path, n, "%s/%s", work, name);
  return len > 0 && (size_t) len < n;
}

static int read_all(const char *path, unsigned char *buf, size_t cap) {
  int fd = open(path, O_RDONLY);
  if (fd < 0) return -1;
  ssize_t r = read(fd, buf, cap);
  close(fd);
  return (int) r;
}

static const unsigned char payload[8] = {'a','b','c','d','e','f','g','h'};

int main(int argc, char **argv) {
  if (argc != 2) { fprintf(stderr, "usage: %s WORKDIR\n", argv[0]); return 2; }
  work = argv[1];
  char path[512];
  unsigned char buf[16];
  int n;

  /* 0. unscripted restore succeeds and has the contents (harness sanity). */
  if (!make_path(path, sizeof path, "plain")) return 2;
  unlink(path);
  armed = 0;
  n = goonix_restore_node(path, 0, 0, payload, sizeof payload);
  int got = n == 0 ? read_all(path, buf, sizeof buf) : -1;
  check("plain_restore",
        n == 0 && got == 8 && memcmp(buf, payload, 8) == 0,
        "rc 0, 8 bytes");
  unlink(path);

  /* 1. zero-progress write with a stale, unrelated errno: must be EIO. */
  if (!make_path(path, sizeof path, "stale")) return 2;
  unlink(path);
  { struct step s[] = { {0, EAGAIN} };
    set_script(s, 1); errno = EAGAIN;
    int r = goonix_restore_node(path, 0, 0, payload, sizeof payload);
    int e = errno; armed = 0;
    check("stale_errno_zero", r == -1 && e == EIO, "-1/EIO");
    unlink(path); }

  /* 2. zero-progress after a partial write: EIO, partial bytes on disk. */
  if (!make_path(path, sizeof path, "partzero")) return 2;
  unlink(path);
  { struct step s[] = { {3, 0}, {0, EAGAIN} };
    set_script(s, 2);
    int r = goonix_restore_node(path, 0, 0, payload, 8);
    int e = errno; armed = 0;
    check("zero_after_partial", r == -1 && e == EIO, "-1/EIO");
    got = read_all(path, buf, sizeof buf);
    check("zero_after_partial_bytes",
          got == 3 && memcmp(buf, payload, 3) == 0, "3 bytes on disk");
    unlink(path); }

  /* 3. zero return with stale errno EINTR: only negatives are retried, so
        this must fail with EIO (a loop that retried on errno alone would
        consume the rest of the script and succeed here). */
  if (!make_path(path, sizeof path, "staleeintr")) return 2;
  unlink(path);
  { struct step s[] = { {0, EINTR} };
    set_script(s, 1); errno = EINTR;
    int r = goonix_restore_node(path, 0, 0, payload, sizeof payload);
    int e = errno; armed = 0;
    check("zero_with_stale_eintr", r == -1 && e == EIO, "-1/EIO");
    unlink(path); }

  /* 4. a negative return keeps its errno. */
  if (!make_path(path, sizeof path, "enospc")) return 2;
  unlink(path);
  { struct step s[] = { {-1, ENOSPC} };
    set_script(s, 1); errno = 0;
    int r = goonix_restore_node(path, 0, 0, payload, 8);
    int e = errno; armed = 0;
    check("negative_error", r == -1 && e == ENOSPC, "-1/ENOSPC");
    unlink(path); }

  /* 5. a negative EINTR is retried and the restore completes. */
  if (!make_path(path, sizeof path, "eintr")) return 2;
  unlink(path);
  { struct step s[] = { {-1, EINTR}, {8, 0} };
    set_script(s, 2);
    int r = goonix_restore_node(path, 0, 0, payload, 8);
    armed = 0;
    got = r == 0 ? read_all(path, buf, sizeof buf) : -1;
    check("eintr_then_success",
          r == 0 && got == 8 && memcmp(buf, payload, 8) == 0, "rc 0, 8 bytes");
    unlink(path); }

  /* 6. partial write then success still restores everything. */
  if (!make_path(path, sizeof path, "partial")) return 2;
  unlink(path);
  { struct step s[] = { {4, 0}, {4, 0} };
    set_script(s, 2);
    int r = goonix_restore_node(path, 0, 0, payload, 8);
    armed = 0;
    got = r == 0 ? read_all(path, buf, sizeof buf) : -1;
    check("partial_then_success",
          r == 0 && got == 8 && memcmp(buf, payload, 8) == 0, "rc 0, 8 bytes");
    unlink(path); }

  printf("RESULT %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
  return failures ? 1 : 0;
}
