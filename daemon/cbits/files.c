/* goonix: byte-path filesystem and POSIX-lock operations. */
#define _GNU_SOURCE
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include <dirent.h>
#if defined(__linux__)
#include <sys/syscall.h>
#ifndef RENAME_EXCHANGE
#define RENAME_EXCHANGE (1 << 1)
#endif
#endif

int goonix_restore_node(const char *path, int kind, int executable,
                        const unsigned char *data, uint64_t length) {
  if (kind == 0) {
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0666);
    if (fd < 0) return -1;
    uint64_t done = 0;
    while (done < length) {
      ssize_t n = write(fd, data + done, length - done);
      if (n < 0 && errno == EINTR) continue;
      if (n < 0) { int saved = errno; close(fd); errno = saved; return -1; }
      /* No progress on a nonempty write.  Only negative returns set errno. */
      if (n == 0) { close(fd); errno = EIO; return -1; }
      done += n;
    }
    if (close(fd) < 0) return -1;
    if (executable && chmod(path, 0755) < 0) return -1;
    return 0;
  }
  if (kind == 1) return symlink((const char *)data, path);
  if (kind == 2) return mkdir(path, 0777);
  errno = EINVAL;
  return -1;
}

int goonix_canonicalize(const char *path) {
  struct stat st;
  if (lstat(path, &st) < 0) return -1;
  if (!S_ISLNK(st.st_mode)) {
    mode_t mode = 0444 | ((st.st_mode & S_IXUSR) ? 0111 : 0);
    if (chmod(path, mode) < 0) return -1;
  }
  /* Match canonicalisePathMetaData_ in nix/libstore/local-store.cc: take
     ownership of the output for the daemon (root).  A build user's output
     arrives owned by that user; the store item must be root-owned.  lchown
     leaves symlinks' targets alone, as in the C++ daemon. */
  if (st.st_uid != geteuid()) {
    if (lchown(path, geteuid(), getegid()) < 0) return -1;
  }
  struct timeval times[2];
  times[0].tv_sec = st.st_atime;
  times[0].tv_usec = 0;
  times[1].tv_sec = 1;
  times[1].tv_usec = 0;
  return lutimes(path, times);
}

int goonix_lock_exclusive(const char *path) {
  int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = F_WRLCK;
  lock.l_whence = SEEK_SET;
  while (fcntl(fd, F_SETLKW, &lock) < 0) {
    if (errno != EINTR) { int saved = errno; close(fd); errno = saved; return -1; }
  }
  struct stat st;
  if (fstat(fd, &st) < 0) { int saved = errno; close(fd); errno = saved; return -1; }
  if (st.st_size != 0) { close(fd); errno = EAGAIN; return -1; }
  return fd;
}

int goonix_unlock_delete(int fd, const char *path) {
  /* Mark only a file which is gone: a mark on one which stays under its name
   * would send every later holder looking for a replacement, for ever. */
  if (unlink(path) == 0 || errno == ENOENT) {
    ssize_t ignored = write(fd, "d", 1);
    (void)ignored;
  }
  return close(fd);
}

/* A deleted lock file is marked by its last holder. While we waited for its
 * lock, another process may have opened the replacement at the same name.  A
 * marked file which is still under its name was not removed, as an earlier
 * daemon could leave it, and is the current one. */
int goonix_lock_stale(int fd, const char *path) {
  struct stat held, named;
  if (fstat(fd, &held) < 0) return -1;
  if (held.st_size == 0) return 0;
  if (stat(path, &named) < 0) return 1;
  return held.st_dev != named.st_dev || held.st_ino != named.st_ino;
}

int goonix_make_symlink(const char *target, const char *link) {
  return symlink(target, link);
}

int goonix_rename(const char *from, const char *to) {
  return rename(from, to);
}

/* Exchange the names of the items at A and B, so that each is there
   throughout.  0 when done, 1 when this system cannot, -1 on error.  */
int goonix_exchange(const char *a, const char *b) {
#if defined(__linux__) && defined(SYS_renameat2)
  if (syscall(SYS_renameat2, AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE) == 0)
    return 0;
  return errno == ENOSYS || errno == EINVAL || errno == EOPNOTSUPP ? 1 : -1;
#else
  (void) a;
  (void) b;
  return 1;
#endif
}

/* goonix: CA rewrite restores mtime=1, atime unchanged (C++ rewriteTree's
   utimensat {UTIME_OMIT, {1,0}}); follow links for files/dirs, not for the
   symlink case (kind 1 uses AT_SYMLINK_NOFOLLOW). */
int goonix_restore_mtime(const char *path, int nofollow) {
  struct timespec times[2];
  times[0].tv_sec = 0;
  times[0].tv_nsec = UTIME_OMIT;
  times[1].tv_sec = 1;
  times[1].tv_nsec = 0;
  return utimensat(AT_FDCWD, path, times, nofollow ? AT_SYMLINK_NOFOLLOW : 0);
}

int goonix_mkdir_parents(const char *path, mode_t mode) {
  size_t n = strlen(path);
  char copy[n + 1];
  memcpy(copy, path, n + 1);
  for (size_t i = 1; i <= n; i++) {
    if (copy[i] == '/' || copy[i] == '\0') {
      char saved = copy[i];
      copy[i] = '\0';
      if (mkdir(copy, mode) < 0 && errno != EEXIST) return -1;
      copy[i] = saved;
    }
  }
  return 0;
}

int goonix_open_lock(const char *path, int create) {
  return open(path, O_RDWR | (create ? O_CREAT : 0) | O_CLOEXEC, 0600);
}

int goonix_lock_shared(const char *path, int create) {
  int fd = open(path, O_RDWR | (create ? O_CREAT : 0) | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = F_RDLCK;
  lock.l_whence = SEEK_SET;
  while (fcntl(fd, F_SETLKW, &lock) < 0) {
    if (errno != EINTR) { int saved = errno; close(fd); errno = saved; return -1; }
  }
  return fd;
}

int goonix_lock_upgrade(int fd, int write_lock) {
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = write_lock ? F_WRLCK : F_RDLCK;
  lock.l_whence = SEEK_SET;
  while (fcntl(fd, F_SETLKW, &lock) < 0) {
    if (errno != EINTR) return -1;
  }
  return 0;
}

int goonix_lock_nonblocking(int fd, int write_lock) {
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = write_lock ? F_WRLCK : F_RDLCK;
  lock.l_whence = SEEK_SET;
  return fcntl(fd, F_SETLK, &lock);
}

int goonix_write_at_end(int fd, const unsigned char *bytes, uint64_t length) {
  if (lseek(fd, 0, SEEK_END) < 0) return -1;
  while (length) {
    ssize_t n = write(fd, bytes, length);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return -1;
    bytes += n;
    length -= n;
  }
  return 0;
}

int goonix_dedup_link(const char *path, const char *link_path,
                      char *temp_path, size_t temp_cap) {
  const char *slash = strrchr(path, '/');
  char parent[4096];
  if (!slash || (size_t)(slash - path) >= sizeof parent) { errno = ENAMETOOLONG; return -1; }
  memcpy(parent, path, slash - path);
  parent[slash - path] = '\0';
  struct stat parent_stat;
  if (stat(parent, &parent_stat) < 0) return -1;
  if (chmod(parent, parent_stat.st_mode | S_IWUSR | S_IXUSR) < 0) return -1;
  int result = 0;
  for (unsigned int attempt = 0; attempt < 100; ++attempt) {
    struct stat source_stat, link_stat;
    if (lstat(path, &source_stat) < 0) { result = -1; break; }
    if (lstat(link_path, &link_stat) < 0) {
      if (errno != ENOENT) { result = -1; break; }
      /* link_path is missing: create the hard link.  This is the ONLY place
         link(path, link_path) is tried, as in C++ optimise-store.cc (retry:). */
      if (link(path, link_path) == 0) { result = 1; break; }
      if (errno == EEXIST) continue;  /* another process created it; re-stat */
      if (errno == ENOSPC) {
        /* ext4 directory index full: skip dedup for this file, as C++ does
           (printMsg lvlInfo + return), instead of failing the registration. */
        /* dprintf, for one write: fprintf on the unbuffered stderr writes
           a long line in pieces.  */
        dprintf(STDERR_FILENO, "cannot link `%s' to `%s': %s\n",
                link_path, path, strerror(ENOSPC));
        result = 1;
        break;
      }
      result = -1;
      break;
    }
    /* link_path exists.  Same inode: already linked.  Different size: the link
       is corrupt, remove it and retry.  Equal size, different inode: go straight
       to the temp-link step below — do NOT call link(path, link_path), which
       would only return EEXIST (the old loop wasted 100 such attempts). */
    if (source_stat.st_ino == link_stat.st_ino) { result = 1; break; }
    if (source_stat.st_size != link_stat.st_size) {
      if (unlink(link_path) < 0) { result = -1; break; }
      continue;
    }
    break;  /* result stays 0: equal-size target exists, run the temp-link step */
  }
  if (result == 0) {
    size_t length = strlen(temp_path);
    for (unsigned int attempt = 0; attempt < 100; ++attempt) {
      /* Append the pid/attempt suffix INSIDE the caller's buffer.  temp_cap is
         the full allocation size (the caller reserves room for the suffix);
         bounding snprintf to the remaining capacity prevents the heap overflow
         that wrote the suffix past a strlen+1 CString buffer. */
      if (length >= temp_cap) { result = -1; errno = ENAMETOOLONG; break; }
      int written = snprintf(temp_path + length, temp_cap - length,
                             "-%ld-%u", (long)getpid(), attempt);
      if (written < 0 || (size_t)written >= temp_cap - length) {
        result = -1;
        errno = ENAMETOOLONG;
        break;
      }
      if (link(link_path, temp_path) == 0) {
        if (rename(temp_path, path) == 0) result = 2;
        else {
          result = errno == EMLINK ? 1 : -1;
          int saved = errno;
          unlink(temp_path);
          errno = saved;
        }
        break;
      }
      if (errno == EEXIST) continue;
      result = errno == EMLINK ? 1 : -1;
      break;
    }
  }
  int saved = errno;
  if (chmod(parent, parent_stat.st_mode) < 0 && result >= 0) { saved = errno; result = -1; }
  errno = saved;
  return result;
}

/* Walking a tree as C++ _deletePathAt does it (nix/libutil/util.cc): every
   name is looked up in an open directory, no symbolic link is followed, and
   what is changed is what was opened.  Only one directory is open at a time,
   however deep the tree is: it is reached from the one above by name and left
   by "..", which has to lead back where it came from.  */

#if defined(__GNU__)
/* In hurd.c: 0 when no translator is set or running on NAME, one name in the
   directory DIRFD, else -1 with errno EPERM; nothing is started by asking.
   Even lstat starts a passive translator, so this comes before anything else
   that looks at a node.  */
int goonix_hurd_plain_node(int dirfd, const char *name);
/* Not O_NOFOLLOW: with it the C library answers for links and translated
   nodes itself, and lets some of the latter through.  */
#define DIRECTORY_FLAGS (O_RDONLY | O_DIRECTORY | O_NOLINK | O_NOTRANS | O_CLOEXEC)
#define NODE_FLAGS (O_NOLINK | O_NOTRANS | O_CLOEXEC)
#define READ_FLAGS (O_RDONLY | O_NOLINK | O_NOTRANS | O_NONBLOCK | O_CLOEXEC)
/* 1: NAME has no translator, or is not there; 0: it has one; -1: cannot
   tell.  */
static int plain_node(int at, const char *name) {
  if (goonix_hurd_plain_node(at, name) == 0 || errno == ENOENT) return 1;
  return errno == EPERM ? 0 : -1;
}
/* In hurd.c: take the translator off the node FD of OWNER.  */
int goonix_hurd_drop_translator(int fd, uid_t owner);
/* Removing, NAME has a translator: 1 when it is a directory and has none any
   more, 0 when it was something else and is gone, -1 on an error, which is
   EBUSY for a file system that is mounted there.  */
static int clear_translator(int at, const char *name) {
  struct stat st;
  int fd;
  do fd = openat(at, name, NODE_FLAGS);
  while (fd < 0 && errno == EINTR);
  if (fd < 0) return errno == ENOENT ? 0 : -1;
  int result = fstat(fd, &st);
  if (result == 0 && S_ISDIR(st.st_mode))
    result = goonix_hurd_drop_translator(fd, st.st_uid) < 0 ? -1 : 1;
  else if (result == 0)
    result = unlinkat(at, name, 0);
  int saved = errno;
  close(fd);
  errno = saved;
  return result;
}
#else
#define DIRECTORY_FLAGS (O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#define NODE_FLAGS (O_PATH | O_NOFOLLOW | O_CLOEXEC)
#define READ_FLAGS (O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
#define plain_node(at, name) 1
#define clear_translator(at, name) 0
#endif

/* plain_node for the last name of PATH.  */
static int plain_path(const char *path) {
#if defined(__GNU__)
  const char *slash = strrchr(path, '/');
  if (slash == NULL) return plain_node(AT_FDCWD, path);
  char *parent = strndup(path, slash == path ? 1 : slash - path);
  if (parent == NULL) return -1;
  int fd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  free(parent);
  if (fd < 0) return errno == ENOENT ? 1 : -1;
  int plain = plain_node(fd, slash + 1);
  int saved = errno;
  close(fd);
  errno = saved;
  return plain;
#else
  (void) path;
  return 1;
#endif
}

/* What lstat says of the node PATH, asked so that no translator is started on
   the Hurd: O_NOTRANS holds for the last name of a path, and fstat then tells
   of the node below the translator.  Fills MODE, SIZE, LINKS and OWNER and
   returns 0, or 2 when a translator lies on the node; 1 when nothing is at
   PATH; -1 on an error.  */
int goonix_plain_stat(const char *path, uint32_t *mode, uint64_t *size,
                      uint64_t *links, uint32_t *owner) {
  struct stat st;
  int answer = 0;
#if defined(__GNU__)
  int fd;
  do fd = open(path, NODE_FLAGS);
  while (fd < 0 && errno == EINTR);
  if (fd < 0) return errno == ENOENT ? 1 : -1;
  int result = fstat(fd, &st), saved = errno;
  close(fd);
  if (result < 0) { errno = saved; return -1; }
  if (st.st_mode & (S_IPTRANS | S_IATRANS)) answer = 2;
#else
  if (lstat(path, &st) < 0) return errno == ENOENT ? 1 : -1;
#endif
  *mode = (uint32_t)st.st_mode;
  *size = (uint64_t)st.st_size;
  *links = (uint64_t)st.st_nlink;
  *owner = (uint32_t)st.st_uid;
  return answer;
}

/* What a walk does: remove the tree, change what is in it, or copy it.  */
struct walk {
  int removing, copying;
  uint64_t threshold, *freed;   /* removing: the sizes to add up */
  int mounted;                  /* removing: a file system was left */
  int builder_known;            /* changing and copying: the builder's files */
  uid_t builder;
  int owning;                   /* changing: owners, or else modes */
  uid_t owner;
  gid_t group;
  int to;                       /* copying: the directory to copy into */
  int refused;                  /* copying: why, a code of copy_output */
  char *which;                  /* copying: the file refused, WHICH_LEN bytes */
  size_t which_len;
};

/* Open NAME in AT with FLAGS.  A node that its owner may not read is given the
   mode MODE first, for a daemon that is not root.  */
static int open_readable(int at, const char *name, int flags, mode_t mode) {
  int fd = openat(at, name, flags);
  if (fd >= 0 || errno != EACCES) return fd;
#if defined(__linux__) && defined(O_PATH)
  int node = openat(at, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
  if (node < 0) return -1;
  char self[64];
  snprintf(self, sizeof self, "/proc/self/fd/%d", node);
  int changed = chmod(self, mode);
  close(node);
  if (changed < 0) return -1;
#else
  if (fchmodat(at, name, mode, AT_SYMLINK_NOFOLLOW) < 0) return -1;
#endif
  return openat(at, name, flags);
}

static int open_directory(int at, const char *name) {
  return open_readable(at, name, DIRECTORY_FLAGS, 0700);
}

/* Take the set-id and write-by-others bits from the node FD, or give it to
   the new owner.  */
static int change_node(const struct walk *walk, int fd) {
  struct stat st;
  if (fstat(fd, &st) < 0) return -1;
  if (!S_ISDIR(st.st_mode) && st.st_nlink > 1
      && !(walk->builder_known && st.st_uid == walk->builder))
    return 0;                   /* it is somebody's file elsewhere too */
  if (walk->owning) {
#if defined(__linux__)
    return fchownat(fd, "", walk->owner, walk->group, AT_EMPTY_PATH);
#else
    return fchown(fd, walk->owner, walk->group);
#endif
  }
  if (S_ISLNK(st.st_mode) || (st.st_mode & 07777) == (st.st_mode & 01775))
    return 0;
#if defined(__linux__)
  char self[64];
  snprintf(self, sizeof self, "/proc/self/fd/%d", fd);
  return chmod(self, st.st_mode & 01775);
#else
  return fchmod(fd, st.st_mode & 01775);
#endif
}

/* Refuse to copy NAME, for the reason CODE.  */
static int refuse(struct walk *walk, int code, const char *name) {
  walk->refused = code;
  if (walk->which_len > 0)
    snprintf(walk->which, walk->which_len, "%s", name);
  errno = EINVAL;
  return -1;
}

/* Give the new node FD the daemon as owner, MODE, and the time of the store
   (C++ canonicalisePathMetaData).  */
static int finish_node(int fd, mode_t mode, time_t accessed) {
  struct timespec times[2] = { { accessed, 0 }, { 1, 0 } };
  if (fchown(fd, geteuid(), getegid()) < 0) return -1;
  if (fchmod(fd, mode) < 0) return -1;
  return futimens(fd, times);
}

static int write_range(int to, const char *data, size_t length, off_t at) {
  while (length) {
    ssize_t n = pwrite(to, data, length, at);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) return -1;
    if (!n) { errno = EIO; return -1; }
    data += n;
    at += n;
    length -= n;
  }
  return 0;
}

/* With no extent information, read whole destination blocks even across
   short reads. Write adjacent data together, including any partial tail.
   BLOCK is zero for known data extents. */
static int copy_range(int from, int to, off_t at, off_t end,
                      char *buffer, size_t capacity, size_t block) {
  while (at < end) {
    size_t wanted = end - at < (off_t) capacity ? (size_t) (end - at) : capacity;
    size_t used = 0;
    do {
      ssize_t n = pread(from, buffer + used, wanted - used, at + used);
      if (n < 0 && errno == EINTR) continue;
      if (n < 0) return -1;
      if (!n) break;
      used += n;
    } while (used < wanted);

    size_t start = 0;
    if (block) {
      for (size_t i = 0; i + block <= used; i += block) {
        if (buffer[i] || memcmp(buffer + i, buffer + i + 1, block - 1)) continue;
        if (write_range(to, buffer + start, i - start, at + start) < 0) return -1;
        start = i + block;
      }
    }
    if (write_range(to, buffer + start, used - start, at + start) < 0) return -1;
    at += used;
    if (used < wanted) break;
  }
  /* At EOF the source may have shrunk. Extend only to the bytes read. */
  if (!block) return 0;
  int result;
  do result = ftruncate(to, at); while (result < 0 && errno == EINTR);
  return result;
}

/* Copy the SIZE bytes of FROM to TO, which is empty.  The holes of FROM are
   left as holes, where the system tells where they are. */
static int copy_bytes(int from, int to, off_t size) {
  char buffer[1 << 16];
#if defined(SEEK_DATA) && defined(SEEK_HOLE)
  off_t at = 0;
  while (at < size) {
    off_t data = lseek(from, at, SEEK_DATA);
    if (data < 0 && errno == ENXIO) break;  /* a hole up to the end */
    if (data < 0 && at == 0 && (errno == EINVAL || errno == EOPNOTSUPP))
      goto fallback;
    if (data < 0) return -1;
    off_t hole = lseek(from, data, SEEK_HOLE);
    if (hole < 0 && at == 0 && (errno == EINVAL || errno == EOPNOTSUPP))
      goto fallback;
    if (hole < 0 || copy_range(from, to, data, hole < size ? hole : size,
                               buffer, sizeof buffer, 0) < 0)
      return -1;
    at = hole;
  }
  return ftruncate(to, size);
fallback:;
#endif
  struct stat st;
  if (fstat(to, &st) < 0) return -1;
  size_t block = st.st_blksize < 4096 ? 4096 : (size_t) st.st_blksize;
  if (block <= sizeof buffer)
    return copy_range(from, to, 0, size, buffer, sizeof buffer / block * block, block);
  char *large = malloc(block);
  if (!large) return -1;
  int result = copy_range(from, to, 0, size, large, block, block);
  int saved = errno;
  free(large);
  errno = saved;
  return result;
}

/* Make AS in the directory TO a copy of NAME in AT, which is not a directory
   and of which lstat says ST.  */
static int copy_entry(struct walk *walk, int at, const char *name, int to,
                      const char *as, const struct stat *st) {
  if (!S_ISREG(st->st_mode) && !S_ISLNK(st->st_mode))
    return refuse(walk, 2, name);
  if (walk->builder_known && st->st_uid != walk->builder)
    return refuse(walk, 3, name);
  if (S_ISLNK(st->st_mode)) {
    struct timespec times[2] = { { st->st_atime, 0 }, { 1, 0 } };
    char *target = malloc((size_t) st->st_size + 2);
    if (target == NULL) return -1;
    ssize_t length = readlinkat(at, name, target, (size_t) st->st_size + 1);
    int result = -1;
    if (length >= 0) {
      target[length] = '\0';
      if (symlinkat(target, to, as) == 0
          && fchownat(to, as, geteuid(), getegid(), AT_SYMLINK_NOFOLLOW) == 0
          && utimensat(to, as, times, AT_SYMLINK_NOFOLLOW) == 0)
        result = 0;
    }
    int saved = errno;
    free(target);
    errno = saved;
    return result;
  }
  /* The mode is that of before the file is made readable, and what is added
     to it for that leaves the others, which another name of the file shows. */
  int in = open_readable(at, name, READ_FLAGS, (st->st_mode & 07777) | 0400);
  if (in < 0) return -1;
  struct stat opened;
  int result = -1, out = -1;
  if (fstat(in, &opened) < 0) goto out;
  if (!S_ISREG(opened.st_mode)) { refuse(walk, 2, name); goto out; }
  if (walk->builder_known && opened.st_uid != walk->builder) {
    refuse(walk, 3, name);
    goto out;
  }
  out = openat(to, as, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
               0600);
  if (out < 0 || copy_bytes(in, out, opened.st_size) < 0) goto out;
  result = finish_node(out, 0444 | ((st->st_mode & S_IXUSR) ? 0111 : 0),
                       opened.st_atime);
out:;
  int saved = errno;
  close(in);
  if (out >= 0) close(out);
  errno = saved;
  return result;
}

/* Copying, go down from the directory to copy into to a new one, NAME, for
   the builder's directory FD.  */
static int enter_copy(struct walk *walk, int fd, const char *name) {
  struct stat st;
  if (fstat(fd, &st) < 0) return -1;
  if (walk->builder_known && st.st_uid != walk->builder)
    return refuse(walk, 3, name);
  if (mkdirat(walk->to, name, 0700) < 0) return -1;
  int to = openat(walk->to, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (to < 0) return -1;
  close(walk->to);
  walk->to = to;
  return 0;
}

/* The directory FD and all below it have been walked.  */
static int leave_directory(struct walk *walk, int fd) {
  struct stat st;
  if (walk->removing) return 0;
  if (!walk->copying) return change_node(walk, fd);
  if (fstat(fd, &st) < 0) return -1;
  return finish_node(walk->to, 0555, st.st_atime);
}

/* NAME, which is not a directory, in the directory AT.  Removing, it is
   unlinked, and its size counted when it has at most as many links as the
   threshold.  */
static int visit_entry(struct walk *walk, int at, const char *name,
                       const struct stat *st) {
  if (walk->copying) return copy_entry(walk, at, name, walk->to, name, st);
  if (walk->removing) {
    if ((uint64_t) st->st_nlink <= walk->threshold) *walk->freed += st->st_size;
    return unlinkat(at, name, 0) < 0 && errno != ENOENT ? -1 : 0;
  }
  int fd = openat(at, name, NODE_FLAGS);
  if (fd < 0) return -1;
  int result = change_node(walk, fd);
  int saved = errno;
  close(fd);
  errno = saved;
  return result;
}

struct level {
  dev_t dev;
  ino_t ino;
  char **names;                 /* the directories in it not yet walked */
  size_t count, next;
};

static void free_level(struct level *level) {
  for (size_t i = level->next; i < level->count; i++) free(level->names[i]);
  free(level->names);
  level->names = NULL;
  level->count = level->next = 0;
}

/* Visit what is in the directory FD but its directories, and remember the
   names of those in LEVEL.  All names are read before the first is visited: a
   directory read while entries go from it can pass some over.  */
static int walk_level(struct walk *walk, int fd, struct level *level) {
  struct stat st;
  level->names = NULL;
  level->count = level->next = 0;
  if (fstat(fd, &st) < 0) return -1;
  if (!S_ISDIR(st.st_mode)) { errno = ENOTDIR; return -1; }
  level->dev = st.st_dev;
  level->ino = st.st_ino;
  /* Entries leave a directory that its owner may write.  */
  if (walk->removing && (st.st_mode & S_IRWXU) != S_IRWXU
      && fchmod(fd, (st.st_mode & 07777) | S_IRWXU) < 0)
    return -1;
  int copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (copy < 0) return -1;
  DIR *dir = fdopendir(copy);
  if (dir == NULL) { int saved = errno; close(copy); errno = saved; return -1; }
  size_t room = 0;
  struct dirent *entry;
  int result = 0;
  while (result == 0 && (errno = 0, entry = readdir(dir)) != NULL) {
    const char *name = entry->d_name;
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
    if (level->count == room) {
      room = room ? 2 * room : 8;
      char **names = realloc(level->names, room * sizeof *names);
      if (names == NULL) { result = -1; break; }
      level->names = names;
    }
    if ((level->names[level->count] = strdup(name)) == NULL) result = -1;
    else level->count++;
  }
  if (result == 0 && errno != 0) result = -1;
  int saved = errno;
  closedir(dir);
  errno = saved;
  size_t kept = 0;
  for (size_t i = 0; i < level->count; i++) {
    char *name = level->names[i];
    int plain = result == 0 ? plain_node(fd, name) : 1;
    if (plain < 0)
      result = -1;
    else if (plain == 0) {
      /* A node with a translator is not copied.  Removing, it goes, and a
         directory below one is emptied like any other.  */
      if (walk->copying)
        result = refuse(walk, 4, name);
      else if (walk->removing) {
        int cleared = clear_translator(fd, name);
        if (cleared > 0) {
          level->names[kept++] = name;
          continue;
        }
        if (cleared < 0 && errno == EBUSY)
          walk->mounted = 1;    /* another file system: left as it is */
        else
          result = cleared;
      }
    } else if (result == 0) {
      if (fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) < 0)
        result = errno == ENOENT ? 0 : -1;
      else if (S_ISDIR(st.st_mode) && walk->removing && st.st_dev != level->dev)
        walk->mounted = 1;      /* another file system: left as it is */
      else if (S_ISDIR(st.st_mode)) {
        level->names[kept++] = name;
        continue;
      } else
        result = visit_entry(walk, fd, name, &st);
    }
    saved = errno;
    free(name);
    errno = saved;
  }
  level->count = kept;
  return result;
}

/* Walk the directory PATH, what is in a directory before it.  */
static int walk_directory(struct walk *walk, const char *path) {
  struct stat st;
  int fd = open_directory(AT_FDCWD, path);
  if (fd < 0) return -1;
  struct level *levels = NULL;
  size_t depth = 0, room = 0;
  int result = -1;
  for (;;) {
    /* FD is a directory not yet listed: make it the next level.  */
    if (depth == room) {
      room = room ? 2 * room : 32;
      struct level *grown = realloc(levels, room * sizeof *levels);
      if (grown == NULL) goto out;
      levels = grown;
    }
    if (walk_level(walk, fd, &levels[depth]) < 0) {
      free_level(&levels[depth]);
      goto out;
    }
    depth++;
    /* Go up while there is nothing left to go down into.  */
    while (levels[depth - 1].next == levels[depth - 1].count) {
      free_level(&levels[--depth]);
      if (depth == 0) {
        if (walk->removing && walk->mounted)
          errno = EBUSY;        /* what holds the file system stays */
        else
          result = walk->removing ? rmdir(path) : leave_directory(walk, fd);
        goto out;
      }
      struct level *above = &levels[depth - 1];
      int up = openat(fd, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
      if (up < 0) goto out;
      int left = leave_directory(walk, fd);
      int saved = errno;
      close(fd);
      fd = up;
      errno = saved;
      if (left < 0 || fstat(fd, &st) < 0) goto out;
      if (walk->copying) {
        /* The copy is the daemon's alone: its ".." is where it came from.  */
        int to = openat(walk->to, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (to < 0) goto out;
        close(walk->to);
        walk->to = to;
      }
      if (st.st_dev != above->dev || st.st_ino != above->ino) {
        errno = ELOOP;
        goto out;
      }
      char *name = above->names[above->next];
      if (walk->removing && unlinkat(fd, name, AT_REMOVEDIR) < 0
          && !(walk->mounted && (errno == ENOTEMPTY || errno == EEXIST)))
        goto out;
      above->next++;
      free(name);
    }
    struct level *level = &levels[depth - 1];
    int down = open_directory(fd, level->names[level->next]);
    if (down < 0) goto out;
    close(fd);
    fd = down;
    if (walk->copying && enter_copy(walk, fd, level->names[level->next]) < 0)
      goto out;
  }
out:;
  int saved = errno;
  while (depth > 0) free_level(&levels[--depth]);
  free(levels);
  close(fd);
  errno = saved;
  return result;
}

/* Make at DESTINATION, which is not there, a copy of what a build left at
   SOURCE, as new files that are as the store keeps them (C++
   canonicalisePathMetaData): mode 0444 or 0555, the daemon's, dated 1.  Every
   file has to be BUILDER's (-1: anybody's), of a type the store holds and, on
   the Hurd, without a translator.  0; 1 when nothing is at SOURCE; 2, 3 or 4
   for a file of another type, of another owner or with a translator, with its
   name in WHICH, of LENGTH bytes; 5 when others can write SOURCE or it is not
   BUILDER's; -1 on an error.  What was copied before a file was refused stays
   at DESTINATION.  */
int goonix_copy_output(const char *source, const char *destination,
                       int builder, char *which, size_t length) {
  struct walk walk = { .copying = 1, .builder_known = builder != -1,
                       .builder = (uid_t) builder, .to = -1,
                       .which = which, .which_len = length };
  struct stat st;
  int result;
  if (length > 0) which[0] = '\0';
  int plain = plain_path(source);
  if (plain < 0) return -1;
  if (plain == 0) {
    refuse(&walk, 4, source);
    return walk.refused;
  }
  if (lstat(source, &st) < 0) return errno == ENOENT ? 1 : -1;
  if ((!S_ISLNK(st.st_mode) && (st.st_mode & (S_IWGRP | S_IWOTH)))
      || (walk.builder_known && st.st_uid != walk.builder))
    return 5;
  if (S_ISDIR(st.st_mode)) {
    if (mkdir(destination, 0700) < 0) return -1;
    walk.to = open(destination, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (walk.to < 0) return -1;
    result = walk_directory(&walk, source);
    int saved = errno;
    close(walk.to);
    errno = saved;
  } else
    result = copy_entry(&walk, AT_FDCWD, source, AT_FDCWD, destination, &st);
  return result == 0 ? 0 : walk.refused ? walk.refused : -1;
}

/* Let the daemon write the directory PATH, which is not a link, so that it
   can be moved to another directory. */
int goonix_make_writable(const char *path) {
  int fd = open(path, DIRECTORY_FLAGS);
  if (fd < 0) return -1;
  struct stat st;
  int result = fstat(fd, &st) < 0 ? -1
    : fchmod(fd, (st.st_mode & 07777) | S_IWUSR);
  int saved = errno;
  close(fd);
  errno = saved;
  return result;
}

/* What is at PATH: 0 nothing, 1 a directory, 2 something else, a node with a
   translator among them; -1 when that cannot be told.  */
int goonix_node_kind(const char *path) {
  struct stat st;
  int plain = plain_path(path);
  if (plain < 0) return -1;
  if (plain == 0) return 2;
  if (lstat(path, &st) < 0) return errno == ENOENT ? 0 : -1;
  return S_ISDIR(st.st_mode) ? 1 : 2;
}

/* Remove what is at PATH; nothing there is no error.  Add to FREED the size of
   every file, directories apart, that had at most THRESHOLD links.  */
int goonix_delete_tree(const char *path, uint64_t threshold, uint64_t *freed) {
  struct walk walk = { .removing = 1, .threshold = threshold, .freed = freed };
  struct stat st;
  int plain = plain_path(path);
  if (plain < 0) return -1;
  if (plain == 0) {
    int cleared = clear_translator(AT_FDCWD, path);
    if (cleared <= 0) return cleared;
  }
  if (lstat(path, &st) < 0) return errno == ENOENT ? 0 : -1;
  if (!S_ISDIR(st.st_mode))
    return visit_entry(&walk, AT_FDCWD, path, &st);
  return walk_directory(&walk, path);
}

/* The directory PATH as C++ deleteTmpDir keeps one: with OWNING, give what is
   in it to OWNER and GROUP, else take the set-id and write-by-others bits from
   it.  A file with a name elsewhere too that is not BUILDER's (-1: nobody's)
   stays as it is.  */
int goonix_keep_tree(const char *path, int builder, int owning,
                     uid_t owner, gid_t group) {
  struct walk walk = { .builder_known = builder != -1,
                       .builder = (uid_t) builder, .owning = owning,
                       .owner = owner, .group = group };
  int plain = plain_path(path);
  if (plain < 0) return -1;
  if (plain == 0) { errno = EPERM; return -1; }
  return walk_directory(&walk, path);
}

/* What an archive holds is made by the next functions in directories which
   are open: a name is new there, and no link is followed.  */

/* Open the directory PATH.  */
int goonix_open_directory(const char *path) {
  return open(path, DIRECTORY_FLAGS);
}

/* Make the directory NAME in AT and open it.  */
int goonix_new_directory(int at, const char *name) {
  if (mkdirat(at, name, 0777) < 0) return -1;
  return openat(at, name, DIRECTORY_FLAGS);
}

/* The directory above the open directory FD.  */
int goonix_open_parent(int fd) {
  return openat(fd, "..", DIRECTORY_FLAGS);
}

/* Make the file NAME in AT and open it for writing.  */
int goonix_new_file(int at, const char *name) {
  return openat(at, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0666);
}

int goonix_new_symlink(const char *target, int at, const char *name) {
  return symlinkat(target, at, name);
}

int goonix_write_all(int fd, const unsigned char *data, uint64_t length) {
  while (length > 0) {
    ssize_t n = write(fd, data, length);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) return -1;
    /* No progress on a nonempty write.  Only negative returns set errno. */
    if (n == 0) { errno = EIO; return -1; }
    data += n;
    length -= n;
  }
  return 0;
}

/* Like LocalStore, keep space beside the database so a collector can
   release it before opening SQLite.  Failure to reserve is harmless.  */
void goonix_reserve_space(const char *path, int reserve) {
  if (!reserve) {
    unlink(path);
    return;
  }
  const off_t size = 8 * 1024 * 1024;
  struct stat st;
  if (lstat(path, &st) == 0 && st.st_size == size) return;
  int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,
                0600);
  if (fd < 0) return;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1) {
    /* A failed allocation can mean there is too little space even to
       open the database.  Only fall back to writing if the allocation
       operation itself is unavailable.  */
    int error = ENOSYS;
#if defined(_POSIX_ADVISORY_INFO) && _POSIX_ADVISORY_INFO >= 0
    error = posix_fallocate(fd, 0, size);
#endif
    if (error == ENOSYS || error == EOPNOTSUPP) {
      static const unsigned char block[65536] = { 0 };
      for (off_t pos = 0; pos < size; pos += sizeof block) {
        if (goonix_write_all(fd, block, sizeof block) < 0) {
          /* A partial reservation must not fill the filesystem either. */
          if (st.st_size < size) ftruncate(fd, st.st_size);
          break;
        }
      }
    }
    if (st.st_size > size) ftruncate(fd, size);
  }
  close(fd);
}

int goonix_make_executable(int fd) {
  return fchmod(fd, 0755);
}

/* A pipe whose ends are close-on-exec from their birth.  One that is marked
   afterwards is kept by a program which another thread starts in between. */
int goonix_pipe(int fds[2])
{
  return pipe2(fds, O_CLOEXEC);
}
