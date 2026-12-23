/* A file system that is mounted in a tree to be removed is left as it is, and
   the removal says so; the rest of the tree goes.  delete-mounted.sh runs
   this in a mount namespace of its own. */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

int goonix_delete_tree(const char *path, uint64_t threshold, uint64_t *freed);

static void must(int result, const char *what) {
  if (result != 0) { perror(what); exit(2); }
}

static void put(const char *name) {
  FILE *file = fopen(name, "w");
  if (file == NULL) { perror(name); exit(2); }
  fclose(file);
}

static int failed;
static void expect(const char *what, int ok) {
  if (!ok) { printf("FAIL: %s\n", what); failed = 1; }
}

int main(int argc, char **argv) {
  uint64_t freed = 0;
  if (argc != 2) return 2;
  must(chdir(argv[1]), "chdir");
  must(mkdir("tree", 0700), "tree");
  must(mkdir("tree/a", 0700), "tree/a");
  must(mkdir("tree/a/mounted", 0700), "tree/a/mounted");
  must(mkdir("tree/b", 0700), "tree/b");
  put("tree/file");
  put("tree/a/file");
  put("tree/b/file");
  must(mount("none", "tree/a/mounted", "tmpfs", 0, NULL), "mount");
  put("tree/a/mounted/kept");

  int result = goonix_delete_tree("tree", 0, &freed);
  expect("the removal says that something is left", result == -1 && errno == EBUSY);
  expect("what is mounted is there", access("tree/a/mounted/kept", F_OK) == 0);
  expect("the files beside it are gone",
         access("tree/file", F_OK) != 0 && access("tree/a/file", F_OK) != 0);
  expect("the directory beside it is gone", access("tree/b", F_OK) != 0);

  if (access("tree/a/mounted", F_OK) == 0) {
    must(umount("tree/a/mounted"), "umount");
    expect("the rest goes once it is unmounted",
           goonix_delete_tree("tree", 0, &freed) == 0 && access("tree", F_OK) != 0);
  }
  if (!failed) puts("DELETE_MOUNTED_PASS");
  return failed;
}
