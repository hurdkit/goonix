/* Compile this file alone to exercise the copy without extent queries.
   Run on a filesystem that supports sparse files. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

static ssize_t short_read(int fd, void *p, size_t n, off_t at) {
  static int calls;
  if (++calls % 7 == 0) { errno = EINTR; return -1; }
  return pread(fd, p, n > 997 ? 997 : n, at);
}

static ssize_t short_write(int fd, const void *p, size_t n, off_t at) {
  static int calls;
  if (++calls % 5 == 0) { errno = EINTR; return -1; }
  return pwrite(fd, p, n > 503 ? 503 : n, at);
}

#undef SEEK_DATA
#undef SEEK_HOLE
#define pread short_read
#define pwrite short_write
#include "../cbits/files.c"
#undef pread
#undef pwrite

/* Place data at byte offsets FIRST and LAST, or nowhere for -1.
   EXTRA simulates an earlier, larger source size. */
static void check(const char *name, size_t size, long first, long last,
                  size_t extra, size_t block, size_t written_blocks) {
  FILE *src = tmpfile(), *dst = tmpfile();
  assert(src && dst);
  unsigned char *bytes = calloc(size + 1, 1), *copy = malloc(size + 1);
  assert(bytes && copy);
  if (first >= 0) bytes[first] = 17;
  if (last >= 0) bytes[last] = 255;
  assert(fwrite(bytes, 1, size, src) == size && fflush(src) == 0);
  assert(copy_bytes(fileno(src), fileno(dst), size + extra) == 0);
  struct stat st;
  assert(fstat(fileno(dst), &st) == 0);
  assert(st.st_size == (off_t) size);
  assert(fread(copy, 1, size + 1, dst) == size && feof(dst));
  assert(memcmp(bytes, copy, size) == 0);
  printf("%s: %zu bytes, %jd blocks\n", name, size, (intmax_t) st.st_blocks);
  assert((uintmax_t) st.st_blocks * 512 <= written_blocks * block);
  free(bytes);
  free(copy);
  fclose(src);
  fclose(dst);
}

int main(void) {
  FILE *file = tmpfile();
  struct stat st;
  assert(file && fstat(fileno(file), &st) == 0);
  fclose(file);
  size_t b = st.st_blksize < 4096 ? 4096 : st.st_blksize;
  check("empty", 0, -1, -1, 0, b, 0);
  check("one byte", 1, 0, -1, 0, b, 1);
  check("leading", 4*b, 3*b, -1, 0, b, 1);
  check("middle", 4*b, b-1, 3*b, 0, b, 2);
  check("trailing", 4*b, 0, -1, 0, b, 1);
  check("all zero", 32*b, -1, -1, 0, b, 0);
  check("partial tail", 4*b+37, b+b/2, -1, 0, b, 2);
  check("partial data", 4*b+37, 4*b+36, -1, 0, b, 1);
  check("shrank", 3*b, b/2, -1, b, b, 1);
  puts("sparse copy: PASS");
  return 0;
}
