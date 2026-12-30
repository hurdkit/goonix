/* The Hurd's part of running builds, daemon/cbits/hurd.c: ending a build
   user's processes or a builder's group, and telling translated nodes
   apart.  Run as root on a
   Hurd with an empty directory, which others may search, as argument; no
   daemon or Guix is needed.  */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <hurd.h>
#include <hurd/auth.h>
#include <hurd/process.h>
#include <mach.h>
#include <mach/thread_switch.h>

int goonix_hurd_begin_user (uid_t uid);
int goonix_hurd_end_user (uid_t uid, char *diag, size_t diag_len);
int goonix_hurd_forget_user (uid_t uid);
int goonix_hurd_end_group (pid_t group, char *diag, size_t diag_len);
int goonix_hurd_plain_node (int dirfd, const char *name);

/* Users without processes of their own on the system.  */
#define BUILD 54321
#define SECOND_BUILD 54322
#define OTHER 54323

static int cases, failures;
static int reports[2], heartbeats[2], complaints[2];
static const char *self;

static void
ok (int good, const char *what)
{
  printf ("%s %d - %s\n", good ? "ok" : "not ok", ++cases, what);
  if (!good)
    failures++;
}

static void
die (const char *what)
{
  printf ("Bail out! %s: %s\n", what, strerror (errno));
  exit (1);
}

static void
timed_out (int sig)
{
  static const char text[] = "Bail out! timed out\n";
  ssize_t written = write (STDOUT_FILENO, text, sizeof text - 1);
  _exit (written > 0 ? 1 : 2);
  (void) sig;
}

/* What the proc server says of PID: 1 owned, by *OWNER; 0 without an owner;
   -1 no such process.  */
static int
owner_of (pid_t pid, uid_t *owner)
{
  int buffer[sizeof (struct procinfo) / sizeof (int) + 16]
    __attribute__ ((aligned (__alignof__ (struct procinfo))));
  int *info = buffer, flags = 0, result;
  mach_msg_type_number_t len = sizeof buffer / sizeof buffer[0];
  char *waits = NULL;
  mach_msg_type_number_t waits_len = 0;
  process_t proc = getproc ();
  error_t err = proc_getprocinfo (proc, pid, &flags, &info, &len,
                                  &waits, &waits_len);
  mach_port_deallocate (mach_task_self (), proc);
  if (err)
    return -1;
  const struct procinfo *pi = (const struct procinfo *) info;
  result = !(pi->state & PI_NOTOWNED);
  *owner = pi->owner;
  if (info != buffer)
    vm_deallocate (mach_task_self (), (vm_address_t) info, len * sizeof *info);
  return result;
}

static int
processes_of (uid_t uid)
{
  process_t proc = getproc ();
  pid_t buffer[256], *pids = buffer;
  mach_msg_type_number_t len = sizeof buffer / sizeof buffer[0];
  int found = 0;
  if (proc_getallpids (proc, &pids, &len))
    die ("proc_getallpids");
  mach_port_deallocate (mach_task_self (), proc);
  for (mach_msg_type_number_t i = 0; i < len; i++)
    {
      uid_t owner;
      if (owner_of (pids[i], &owner) == 1 && owner == uid)
        found++;
    }
  if (pids != buffer)
    vm_deallocate (mach_task_self (), (vm_address_t) pids, len * sizeof *pids);
  return found;
}

static task_t
task_of_pid (pid_t pid)
{
  process_t proc = getproc ();
  task_t task = MACH_PORT_NULL;
  if (proc_pid2task (proc, pid, &task) || !MACH_PORT_VALID (task))
    task = MACH_PORT_NULL;
  mach_port_deallocate (mach_task_self (), proc);
  return task;
}

static pid_t
pid_of_task (task_t task)
{
  process_t proc = getproc ();
  pid_t pid = -1;
  if (proc_task2pid (proc, task, &pid))
    die ("proc_task2pid");
  mach_port_deallocate (mach_task_self (), proc);
  return pid;
}

static int
alive (task_t task)
{
  struct task_basic_info info;
  mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
  return MACH_PORT_VALID (task)
    && !task_info (task, TASK_BASIC_INFO, (task_info_t) &info, &count);
}

__attribute__ ((noreturn, noinline, optimize ("no-stack-protector")))
static void
wait_forever (void)
{
  for (;;)
    thread_switch (MACH_PORT_NULL, SWITCH_OPTION_WAIT, 100);
}

/* A task made without telling the proc server, so that it has no owner; with
   a thread in it when RUNNING.  */
static task_t
unowned_task (int running)
{
  task_t task;
  if (task_create (mach_task_self (), 1, &task))
    die ("task_create");
  if (running)
    {
      thread_t thread;
      vm_address_t stack = 0;
      vm_size_t size = 16 * vm_page_size;
      if (thread_create (task, &thread)
          || mach_setup_thread (task, thread, (void *) wait_forever,
                                &stack, &size)
          || thread_resume (thread))
        die ("thread in a new task");
      mach_port_deallocate (mach_task_self (), thread);
    }
  return task;
}

static void
report (const char *role, pid_t pid)
{
  char line[64];
  int len = snprintf (line, sizeof line, "%s %d\n", role, (int) pid);
  if (write (reports[1], line, len) != len)
    _exit (97);
}

static pid_t
start (void (*body) (void))
{
  pid_t pid = fork ();
  if (pid < 0)
    die ("fork");
  if (pid == 0)
    {
      body ();
      _exit (99);
    }
  return pid;
}

static void
become (uid_t uid)
{
  if (setgroups (0, NULL) || setgid (uid) || setuid (uid))
    _exit (98);
}

static void
sleep_forever (void)
{
  for (;;)
    pause ();
}

/* Forks and exits, again and again.  */
static void
chain (void)
{
  for (;;)
    {
      pid_t next = fork ();
      if (next > 0)
        _exit (0);
      ssize_t written = write (heartbeats[1], ".", 1);
      (void) written;
      usleep (next < 0 ? 10000 : 1000);
    }
}

static void
stopped (void)
{
  report ("stopped", getpid ());
  raise (SIGSTOP);
  sleep_forever ();
}

static void
exec_again (void)
{
  report ("exec", getpid ());
  execl (self, self, "--sleep", (char *) NULL);
  _exit (96);
}

static void
no_arguments (void)
{
  if (proc_set_arg_locations (getproc (), 0x1000, 0x1000))
    _exit (95);
  report ("no-arguments", getpid ());
  sleep_forever ();
}

static void
own_session (void)
{
  if (setsid () < 0)
    _exit (94);
  report ("session", getpid ());
  sleep_forever ();
}

static void
many_children (void)
{
  for (int i = 0; i < 20; i++)
    if (fork () == 0)
      sleep_forever ();
  report ("many", getpid ());
  sleep_forever ();
}

static void give_up_ids (void);

static void
no_ids (void)
{
  give_up_ids ();
  report ("no-ids", getpid ());
  sleep_forever ();
}

/* What the kernel's notice of a new task is numbered, as it reaches the
   reader of a task namespace.  */
#define NEW_TASK_NOTICE 4400

/* The rights to answer what has been asked of this process.  */
static mach_port_t unanswered[512];
static unsigned int n_unanswered;

/* Give the rights up, so that the proc server answers for itself while the
   processes asked about are still there; then go.  */
static void
let_go (int sig)
{
  for (unsigned int i = 0; i < n_unanswered; i++)
    mach_port_deallocate (mach_task_self (), unanswered[i]);
  usleep (500000);
  _exit (0);
  (void) sig;
}

/* Take the next message from NOTIFY, and answer nothing: what the proc server
   asks there stays unanswered.  1 for the notice of a new task.  */
static int
take (mach_port_t notify)
{
  union
  {
    mach_msg_header_t head;
    char bytes[4096];
  } message;
  if (mach_msg (&message.head, MACH_RCV_MSG, 0, sizeof message, notify,
                MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL))
    _exit (90);
  if (message.head.msgh_id != NEW_TASK_NOTICE)
    {
      if (n_unanswered < sizeof unanswered / sizeof unanswered[0])
        unanswered[n_unanswered++] = message.head.msgh_remote_port;
      return 0;
    }
  mach_msg_destroy (&message.head);
  return 1;
}

__attribute__ ((noreturn))
static void
hold (mach_port_t notify)
{
  for (;;)
    take (notify);
}

/* Make a task namespace with TASKS tasks in it; report the first as ROLE.
   Returns the namespace's port.  */
static mach_port_t
make_namespace (int tasks, const char *role)
{
  mach_port_t notify;
  task_t first = MACH_PORT_NULL;
  if (mach_port_allocate (mach_task_self (), MACH_PORT_RIGHT_RECEIVE, &notify)
      || proc_make_task_namespace (getproc (), notify,
                                   MACH_MSG_TYPE_MAKE_SEND)
      || signal (SIGUSR1, let_go) == SIG_ERR)
    _exit (91);
  for (int i = 0; i < tasks; i++)
    {
      task_t task;
      if (task_create (mach_task_self (), 0, &task))
        _exit (91);
      if (i == 0)
        first = task;
    }
  /* A task is in the namespace once the proc server has said so there.  */
  for (int heard = 0; heard < tasks;)
    heard += take (notify);
  if (tasks > 0)
    report (role, pid_of_task (first));
  return notify;
}

static void
namespace_maker (void)
{
  mach_port_t notify = make_namespace (1, "member");
  report ("namespace-maker", getpid ());
  hold (notify);
}

/* Another user's, with many tasks in it.  */
static void
other_namespace_maker (void)
{
  become (OTHER);
  mach_port_t notify = make_namespace (21, "member");
  report ("namespace-maker", getpid ());
  hold (notify);
}

/* Gives up every user id, which leaves it without an owner.  */
static void
give_up_ids (void)
{
  auth_t none;
  if (auth_makeauth (getauth (), NULL, MACH_MSG_TYPE_COPY_SEND, 0,
                     NULL, 0, NULL, 0, NULL, 0, NULL, 0, &none)
      || setauth (none))
    _exit (93);
}

/* The child is there before its parent makes a namespace, and then makes one
   of its own, in a process that runs as the build user.  */
static void
child_of_a_maker (int go)
{
  char byte;
  if (read (go, &byte, 1) != 1)
    _exit (86);
  mach_port_t notify = make_namespace (1, "inner-member");
  report ("inner", getpid ());
  hold (notify);
}

/* A builder that does that.  */
static void
nesting_builder (void)
{
  int go[2];
  if (setpgid (0, 0) || pipe (go))
    _exit (87);
  become (BUILD);
  if (fork () == 0)
    child_of_a_maker (go[0]);
  mach_port_t notify = make_namespace (1, "member");
  if (write (go[1], ".", 1) != 1)
    _exit (85);
  report ("builder", getpid ());
  hold (notify);
}

/* Not a build's: it is root's, and its child is the build user's.  */
static void
root_over_build_child (void)
{
  int go[2];
  if (setpgid (0, 0) || pipe (go))
    _exit (87);
  if (fork () == 0)
    {
      become (BUILD);
      child_of_a_maker (go[0]);
    }
  make_namespace (0, NULL);
  if (write (go[1], ".", 1) != 1)
    _exit (85);
  sleep_forever ();
}

static void
maker_without_ids (void)
{
  mach_port_t notify = make_namespace (1, "member");
  give_up_ids ();
  report ("namespace-maker", getpid ());
  hold (notify);
}

/* A builder whose child makes a namespace and then gives up its ids.  */
static void
builder_of_maker_without_ids (void)
{
  if (setpgid (0, 0))
    _exit (87);
  become (BUILD);
  report ("builder", getpid ());
  start (maker_without_ids);
  sleep_forever ();
}

/* A builder leads a process group of its own.  */
static void
builder (void)
{
  if (setpgid (0, 0))
    _exit (87);
  become (BUILD);
  report ("builder", getpid ());
  start (chain);
  start (stopped);
  start (exec_again);
  start (no_arguments);
  start (own_session);
  start (many_children);
  start (no_ids);
  start (namespace_maker);
  report ("running-task", pid_of_task (unowned_task (1)));
  report ("idle-task", pid_of_task (unowned_task (0)));
  sleep_forever ();
}

static void
small_builder (void)
{
  if (setpgid (0, 0))
    _exit (87);
  become (BUILD);
  report ("builder", getpid ());
  report ("running-task", pid_of_task (unowned_task (1)));
  report ("idle-task", pid_of_task (unowned_task (0)));
  sleep_forever ();
}

/* The same without the task without a thread: the proc server ends a task
   which has not started and has no thread that can run when its creator
   ends (end_unfinished_task), and the test makes that task for the case
   below where its creator has to stay.  */
static void
small_builder_running (void)
{
  if (setpgid (0, 0))
    _exit (87);
  become (BUILD);
  report ("builder", getpid ());
  report ("running-task", pid_of_task (unowned_task (1)));
  sleep_forever ();
}

/* A process of the build user which runs on.  */
static void
quiet_builder (void)
{
  if (setpgid (0, 0))
    _exit (87);
  become (BUILD);
  sleep_forever ();
}

static void
root_bystander (void)
{
  report ("root", getpid ());
  sleep_forever ();
}

static void
other_bystander (void)
{
  become (OTHER);
  report ("other", getpid ());
  sleep_forever ();
}

/* Forks all the time, as root, and complains of a child that does not end as
   it should.  */
static void
forking_bystander (void)
{
  report ("forker", getpid ());
  for (;;)
    {
      int status = 0;
      pid_t child = fork ();
      if (child == 0)
        _exit (0);
      if (child < 0 || waitpid (child, &status, 0) != child || status != 0)
        {
          ssize_t written = write (complaints[1], "!", 1);
          (void) written;
        }
      usleep (2000);
    }
}

struct reported { char role[32]; pid_t pid; task_t task; };

/* Read N reports, one to a line.  */
static void
gather (struct reported *them, int n)
{
  char text[1024];
  size_t used = 0;
  int got = 0;
  while (got < n)
    {
      struct pollfd in = { .fd = reports[0], .events = POLLIN };
      if (poll (&in, 1, 20000) <= 0)
        die ("waiting for the processes to start");
      /* One byte at a time: nothing past the last line is taken.  */
      if (read (reports[0], text + used, 1) != 1)
        die ("read report");
      if (text[used] != '\n')
        {
          if (++used >= sizeof text - 1)
            die ("long report");
          continue;
        }
      text[used] = '\0';
      int pid;
      if (sscanf (text, "%31s %d", them[got].role, &pid) != 2)
        die ("bad report");
      them[got].pid = pid;
      got++;
      used = 0;
    }
  /* Let them get where they are going: stopped, exec'd, paused.  */
  usleep (700000);
  for (int i = 0; i < n; i++)
    {
      them[i].task = task_of_pid (them[i].pid);
      if (them[i].task == MACH_PORT_NULL)
        {
          printf ("# %s, process %d, is not there\n", them[i].role,
                  (int) them[i].pid);
          die ("a process that was started has gone");
        }
    }
}

static struct reported *
by_role (struct reported *them, int n, const char *role)
{
  for (int i = 0; i < n; i++)
    if (strcmp (them[i].role, role) == 0)
      return &them[i];
  errno = ENOENT;
  die (role);
  return NULL;
}

static int
drain (int fd)
{
  char buffer[4096];
  int total = 0;
  ssize_t n;
  while ((n = read (fd, buffer, sizeof buffer)) > 0)
    total += n;
  return total;
}

static void
reap (void)
{
  while (waitpid (-1, NULL, WNOHANG) > 0)
    ;
}

static void
release_all (struct reported *them, int n)
{
  for (int i = 0; i < n; i++)
    if (MACH_PORT_VALID (them[i].task))
      mach_port_deallocate (mach_task_self (), them[i].task);
}

static int
end_user (uid_t uid, const char *what)
{
  char diag[1024];
  struct timespec from, to;
  clock_gettime (CLOCK_MONOTONIC, &from);
  int result = goonix_hurd_end_user (uid, diag, sizeof diag);
  clock_gettime (CLOCK_MONOTONIC, &to);
  printf ("# %s: %d after %ld ms%s%s\n", what, result,
          (long) ((to.tv_sec - from.tv_sec) * 1000
                  + (to.tv_nsec - from.tv_nsec) / 1000000),
          result ? ": " : "", result ? diag : "");
  if (result == 0 && diag[0] != '\0')
    ok (0, "nothing is said when nothing remains");
  return result;
}

/* Like end_user, and true when the call returned 0 within MS milliseconds.  */
static int
end_user_within (uid_t uid, long ms, const char *what)
{
  char diag[1024];
  struct timespec from, to;
  clock_gettime (CLOCK_MONOTONIC, &from);
  int result = goonix_hurd_end_user (uid, diag, sizeof diag);
  clock_gettime (CLOCK_MONOTONIC, &to);
  long took = (long) ((to.tv_sec - from.tv_sec) * 1000
                      + (to.tv_nsec - from.tv_nsec) / 1000000);
  printf ("# %s: %d after %ld ms%s%s\n", what, result, took,
          result ? ": " : "", result ? diag : "");
  return result == 0 && took <= ms;
}

/* The time the call takes, in nanoseconds, and its result; DIAG keeps why
   it failed.  */
static long long
end_user_ns (uid_t uid, int *result, char *diag, size_t diag_len)
{
  struct timespec from, to;
  clock_gettime (CLOCK_MONOTONIC, &from);
  *result = goonix_hurd_end_user (uid, diag, diag_len);
  clock_gettime (CLOCK_MONOTONIC, &to);
  return (to.tv_sec - from.tv_sec) * 1000000000LL
    + (to.tv_nsec - from.tv_nsec);
}

static int
compare_ns (const void *a, const void *b)
{
  long long x = *(const long long *) a, y = *(const long long *) b;
  return (x > y) - (x < y);
}

static void
print_times (const char *what, long long *times, int n)
{
  qsort (times, n, sizeof *times, compare_ns);
  double median = n % 2 ? times[n / 2] / 1e6
    : (times[n / 2 - 1] + times[n / 2]) / 2e6;
  printf ("# %s: median %.1f ms, longest %.1f ms\n",
          what, median, times[n - 1] / 1e6);
}

/* The names of ports and the references to send rights and dead names.  */
static void
count_ports (unsigned long *names, unsigned long *refs)
{
  mach_port_t *list;
  mach_port_type_t *types;
  mach_msg_type_number_t n, n_types;
  if (mach_port_names (mach_task_self (), &list, &n, &types, &n_types))
    die ("mach_port_names");
  *names = n;
  *refs = 0;
  for (mach_msg_type_number_t i = 0; i < n; i++)
    {
      mach_port_urefs_t urefs;
      if ((types[i] & MACH_PORT_TYPE_SEND)
          && !mach_port_get_refs (mach_task_self (), list[i],
                                  MACH_PORT_RIGHT_SEND, &urefs))
        *refs += urefs;
      if ((types[i] & MACH_PORT_TYPE_DEAD_NAME)
          && !mach_port_get_refs (mach_task_self (), list[i],
                                  MACH_PORT_RIGHT_DEAD_NAME, &urefs))
        *refs += urefs;
    }
  vm_deallocate (mach_task_self (), (vm_address_t) list, n * sizeof *list);
  vm_deallocate (mach_task_self (), (vm_address_t) types,
                 n_types * sizeof *types);
}

static void
check_processes (void)
{
  static const char *const ended[] = {
    "builder", "stopped", "exec", "no-arguments", "session", "many",
    "no-ids", "running-task", "idle-task", "namespace-maker", "member"
  };
  enum { BUILD_REPORTS = sizeof ended / sizeof ended[0] };
  struct reported bystanders[3], build[BUILD_REPORTS];
  char text[160];
  uid_t owner;

  ok (goonix_hurd_end_user (0, text, sizeof text) == -1 && errno == EPERM,
      "root is refused");
  ok (goonix_hurd_end_user (getuid (), text, sizeof text) == -1
      && errno == EPERM, "the caller's own user is refused");
  ok (goonix_hurd_begin_user (0) == -1 && errno == EPERM,
      "no build is noted for root");

  pid_t root = start (root_bystander);
  pid_t other = start (other_bystander);
  pid_t forker = start (forking_bystander);
  gather (bystanders, 3);
  /* A task without an owner which there was before the build.  */
  task_t older = unowned_task (1);

  if (goonix_hurd_begin_user (BUILD))
    die ("goonix_hurd_begin_user");
  pid_t child = start (builder);
  gather (build, BUILD_REPORTS);

  ok (owner_of (by_role (build, BUILD_REPORTS, "builder")->pid, &owner) == 1
      && owner == BUILD, "the builder runs as the build user");
  ok (owner_of (by_role (build, BUILD_REPORTS, "running-task")->pid,
                &owner) == 0
      && owner_of (by_role (build, BUILD_REPORTS, "idle-task")->pid,
                   &owner) == 0
      && owner_of (by_role (build, BUILD_REPORTS, "no-ids")->pid, &owner) == 0,
      "three of the build's processes have no owner");
  {
    char *args = NULL;
    mach_msg_type_number_t len = 0;
    process_t proc = getproc ();
    error_t err
      = proc_getprocargs (proc,
                          by_role (build, BUILD_REPORTS, "no-arguments")->pid,
                          &args, &len);
    mach_port_deallocate (mach_task_self (), proc);
    if (!err && len)
      vm_deallocate (mach_task_self (), (vm_address_t) args, len);
    ok (err != 0, "the arguments of one of them cannot be read");
  }
  drain (heartbeats[0]);
  usleep (300000);
  ok (drain (heartbeats[0]) > 0, "one of them forks all the time");

  ok (end_user (BUILD, "ending the build user") == 0,
      "the build user's processes are ended");

  for (int i = 0; i < BUILD_REPORTS; i++)
    {
      snprintf (text, sizeof text, "%s has ended", ended[i]);
      ok (!alive (by_role (build, BUILD_REPORTS, ended[i])->task), text);
    }
  drain (heartbeats[0]);
  usleep (700000);
  ok (drain (heartbeats[0]) == 0, "the forking chain has ended");
  {
    int seen = 0;
    for (int i = 0; i < 10; i++, usleep (50000))
      seen += processes_of (BUILD);
    ok (seen == 0, "no process of the build user appears");
  }
  {
    int status = 0;
    ok (waitpid (child, &status, 0) == child && WIFSIGNALED (status)
        && WTERMSIG (status) == SIGKILL,
        "the builder's parent sees that it was killed");
  }
  ok (alive (by_role (bystanders, 3, "root")->task), "root's process runs on");
  ok (alive (by_role (bystanders, 3, "other")->task),
      "another user's process runs on");
  ok (alive (older), "an older task without an owner runs on");
  usleep (300000);
  ok (alive (by_role (bystanders, 3, "forker")->task)
      && drain (complaints[0]) == 0,
      "a root process that forks all the time is not disturbed");
  release_all (build, BUILD_REPORTS);

  ok (end_user (BUILD, "ending a user without processes") == 0,
      "a user without processes is left without them");

  /* A child of the test which ended and is not reaped yet.  Hurdkit's proc
     server leaves dead ones out of its list (prociterate skips p_dead), so
     a round here never sees it; a proc server that lists it and answers
     ESRCH every round is what these cases guard against.  A process which
     was dead when the list was made cannot have made one of the user
     since, so the next round has to know it for dead.  */
  {
    pid_t gone = fork ();
    if (gone < 0)
      die ("fork");
    if (gone == 0)
      _exit (0);
    usleep (200000);
    ok (end_user_within (BUILD, 1000,
                         "ending beside a child that ended, not reaped"),
        "an unreaped child is no loss");
    waitpid (gone, NULL, 0);
  }
  /* The same child, after it took the user's id.  */
  {
    pid_t gone = fork ();
    if (gone < 0)
      die ("fork");
    if (gone == 0)
      {
        if (setgroups (0, NULL) || setgid (BUILD) || setuid (BUILD))
          _exit (98);
        _exit (0);
      }
    usleep (200000);
    ok (end_user_within (BUILD, 1000,
                         "ending beside a child of the user that ended, not reaped"),
        "an unreaped child of the user is no loss");
    waitpid (gone, NULL, 0);
  }
  /* The same with a process of the user which runs on: the way with the
     pauses, and still within the second.  */
  {
    pid_t gone = fork ();
    if (gone < 0)
      die ("fork");
    if (gone == 0)
      _exit (0);
    pid_t running = start (quiet_builder);
    usleep (200000);
    ok (end_user_within (BUILD, 1000,
                         "ending beside an unreaped child, with a process of the user"),
        "an unreaped child is no loss beside a process of the user");
    waitpid (gone, NULL, 0);
    waitpid (running, NULL, 0);
  }

  /* Without the first call nothing says which tasks are new.  The task
     without a thread is made here and not by the builder, so that its
     creator stays: one which has not started and has no thread that can
     run is ended with its creator by the proc server (end_unfinished_task
     in proc/mgt.c).  */
  {
    struct reported small[3];
    task_t idle = unowned_task (0);
    report ("idle-task", pid_of_task (idle));
    pid_t pid = start (small_builder_running);
    gather (small, 3);
    ok (end_user (BUILD, "ending without a noted build") == 0
        && !alive (by_role (small, 3, "builder")->task)
        && alive (by_role (small, 3, "running-task")->task)
        && alive (by_role (small, 3, "idle-task")->task),
        "without a noted build, tasks without an owner are left alone");
    waitpid (pid, NULL, 0);
    task_terminate (by_role (small, 3, "running-task")->task);
    task_terminate (by_role (small, 3, "idle-task")->task);
    release_all (small, 3);
    mach_port_deallocate (mach_task_self (), idle);
  }

  /* Two builds noted: a new task without an owner may be either's.  */
  {
    struct reported small[3];
    if (goonix_hurd_begin_user (BUILD)
        || goonix_hurd_begin_user (SECOND_BUILD))
      die ("goonix_hurd_begin_user");
    pid_t pid = start (small_builder);
    gather (small, 3);
    ok (end_user (BUILD, "ending one of two builds") == 0
        && !alive (by_role (small, 3, "builder")->task)
        && alive (by_role (small, 3, "running-task")->task),
        "beside another build, tasks without an owner are left alone");
    ok (end_user (SECOND_BUILD, "ending the other build") == 0
        && !alive (by_role (small, 3, "running-task")->task)
        && !alive (by_role (small, 3, "idle-task")->task),
        "the last build ended takes them");
    waitpid (pid, NULL, 0);
    release_all (small, 3);
  }

  /* No ports are kept, with processes to end and without.  */
  {
    unsigned long names[6], refs[6];
    for (int cycle = 0; cycle < 6; cycle++)
      {
        struct reported small[3];
        if (goonix_hurd_begin_user (BUILD))
          die ("goonix_hurd_begin_user");
        pid_t pid = start (small_builder);
        gather (small, 3);
        if (end_user (BUILD, "ending in a cycle") != 0)
          die ("goonix_hurd_end_user");
        waitpid (pid, NULL, 0);
        release_all (small, 3);
        usleep (200000);
        count_ports (&names[cycle], &refs[cycle]);
        printf ("# cycle %d: %lu names, %lu references\n", cycle,
                names[cycle], refs[cycle]);
      }
    ok (names[5] == names[2] && refs[5] == refs[2],
        "ending builds keeps no ports");
    unsigned long n0, r0, n1, r1;
    if (goonix_hurd_begin_user (BUILD)
        || end_user (BUILD, "warming up") != 0)
      die ("goonix_hurd_begin_user");
    count_ports (&n0, &r0);
    for (int i = 0; i < 20; i++)
      if (goonix_hurd_begin_user (BUILD)
          || goonix_hurd_begin_user (BUILD)
          || goonix_hurd_end_user (BUILD, text, sizeof text))
        die ("noting a build again and again");
    count_ports (&n1, &r1);
    printf ("# 20 times over: %lu/%lu names, %lu/%lu references\n",
            n0, n1, r0, r1);
    ok (n0 == n1 && r0 == r1, "noting and ending a build keeps no ports");
  }

  kill (root, SIGKILL);
  kill (other, SIGKILL);
  kill (forker, SIGKILL);
  waitpid (root, NULL, 0);
  waitpid (other, NULL, 0);
  waitpid (forker, NULL, 0);
  task_terminate (older);
  mach_port_deallocate (mach_task_self (), older);
  release_all (bystanders, 3);
  reap ();
}

/* A builder running as the daemon's own user, in a group of its own.  */
static void
group_builder (void)
{
  if (setpgid (0, 0))
    _exit (88);
  report ("leader", getpid ());
  start (chain);
  start (stopped);
  start (no_arguments);
  start (many_children);
  sleep_forever ();
}

/* How many processes the proc server still lists in GROUP and are running,
   that is, have not ended; -1 when it cannot tell.  With PRINT, say who is
   listed.  An ended process stays in its group until its parent reaps it.  */
static int
running_in_group (pid_t group, int print)
{
  process_t proc = getproc ();
  pid_t buffer[256], *pids = buffer;
  mach_msg_type_number_t len = sizeof buffer / sizeof buffer[0];
  int running = 0, ended = 0;
  error_t err = proc_getpgrppids (proc, group, &pids, &len);
  if (err == ESRCH)
    len = 0;
  else if (err)
    {
      mach_port_deallocate (mach_task_self (), proc);
      return -1;
    }
  for (mach_msg_type_number_t i = 0; i < len; i++)
    {
      int info_buffer[sizeof (struct procinfo) / sizeof (int) + 16]
        __attribute__ ((aligned (__alignof__ (struct procinfo))));
      int *info = info_buffer, flags = 0;
      mach_msg_type_number_t info_len
        = sizeof info_buffer / sizeof info_buffer[0];
      char *waits = NULL;
      mach_msg_type_number_t waits_len = 0;
      if (proc_getprocinfo (proc, pids[i], &flags, &info, &info_len,
                            &waits, &waits_len))
        continue;
      const struct procinfo *pi = (const struct procinfo *) info;
      task_t task = task_of_pid (pids[i]);
      int runs = !(pi->state & PI_ZOMBIE) || alive (task);
      if (runs)
        running++;
      else
        ended++;
      if (print && (runs || ended <= 10))
        printf ("# in group %d: pid %d parent %d state %#x %s\n",
                (int) group, (int) pids[i], (int) pi->ppid,
                (unsigned int) pi->state, runs ? "running" : "ended");
      if (MACH_PORT_VALID (task))
        mach_port_deallocate (mach_task_self (), task);
      if (info != info_buffer)
        vm_deallocate (mach_task_self (), (vm_address_t) info,
                       info_len * sizeof *info);
    }
  if (print)
    printf ("# group %d: %d running, %d ended and not reaped\n",
            (int) group, running, ended);
  if (pids != buffer && len > 0)
    vm_deallocate (mach_task_self (), (vm_address_t) pids, len * sizeof *pids);
  mach_port_deallocate (mach_task_self (), proc);
  return running;
}

static void
check_group (void)
{
  static const char *const ended[] = {
    "leader", "stopped", "no-arguments", "many"
  };
  struct reported them[5];
  char text[1024];

  ok (goonix_hurd_end_group (getpgrp (), text, sizeof text) == -1
      && errno == EPERM, "the caller's own group is refused");
  ok (goonix_hurd_end_group (1, text, sizeof text) == -1 && errno == EPERM,
      "the first group is refused");

  pid_t bystander = start (root_bystander);
  pid_t leader = start (group_builder);
  setpgid (leader, leader);
  gather (them, 5);
  drain (heartbeats[0]);
  usleep (300000);
  ok (drain (heartbeats[0]) > 0, "one of the group forks all the time");

  int result = goonix_hurd_end_group (leader, text, sizeof text);
  if (result)
    printf ("# ending the group: %s\n", text);
  ok (result == 0, "the group's processes are ended");
  for (size_t i = 0; i < sizeof ended / sizeof ended[0]; i++)
    {
      snprintf (text, sizeof text, "%s of the group has ended", ended[i]);
      ok (!alive (by_role (them, 5, ended[i])->task), text);
    }
  drain (heartbeats[0]);
  usleep (700000);
  ok (drain (heartbeats[0]) == 0, "the group's forking chain has ended");
  {
    int status = 0;
    ok (waitpid (leader, &status, 0) == leader && WIFSIGNALED (status)
        && WTERMSIG (status) == SIGKILL,
        "the leader's parent sees that it was killed");
  }
  {
    /* kill (-leader, 0) succeeds as long as a member which has ended is not
       reaped, and the ones orphaned here are not ours to reap: ask only
       that none still runs.  */
    int running = -1;
    for (int i = 0; i < 100 && running; i++, usleep (50000))
      running = running_in_group (leader, 0);
    running_in_group (leader, 1);
    ok (running == 0, "no process of the group is left running");
  }
  ok (alive (by_role (them, 5, "root")->task),
      "a process of another group runs on");
  ok (goonix_hurd_end_group (leader, text, sizeof text) == 0,
      "a group with nothing running is no trouble");

  kill (bystander, SIGKILL);
  waitpid (bystander, NULL, 0);
  release_all (them, 5);
  reap ();
}

/* End USER, and leave in SAID what it wrote on standard error meanwhile.  */
static int
end_listening (uid_t user, const char *what, char *said, size_t len)
{
  int ends[2];
  if (pipe (ends) || fcntl (ends[0], F_SETFL, O_NONBLOCK))
    die ("pipe");
  int saved = dup (STDERR_FILENO);
  if (saved < 0 || dup2 (ends[1], STDERR_FILENO) < 0)
    die ("dup2");
  int result = end_user (user, what);
  int err = errno;
  if (dup2 (saved, STDERR_FILENO) < 0)
    die ("dup2");
  close (saved);
  close (ends[1]);
  ssize_t got = read (ends[0], said, len - 1);
  said[got > 0 ? got : 0] = '\0';
  close (ends[0]);
  printf ("# said: %s\n", said);
  errno = err;
  return result;
}

static long
seconds_since (const struct timespec *from)
{
  struct timespec now;
  clock_gettime (CLOCK_MONOTONIC, &now);
  return now.tv_sec - from->tv_sec;
}

static void
finish (struct reported *them, int n)
{
  for (int i = 0; i < n; i++)
    task_terminate (them[i].task);
  usleep (200000);
  reap ();
  release_all (them, n);
}

/* Somebody else's task namespace that answers nothing.  */
static void
check_foreign_namespace (void)
{
  struct reported them[2], small[3];
  char said[1024], name[32];
  unsigned long n0, r0, n1, r1;
  struct timespec from;

  pid_t maker_pid = start (other_namespace_maker);
  gather (them, 2);
  struct reported *maker = by_role (them, 2, "namespace-maker");
  struct reported *member = by_role (them, 2, "member");
  printf ("# namespace maker: %d, member: %d\n", (int) maker->pid,
          (int) member->pid);
  snprintf (name, sizeof name, " %d", (int) member->pid);

  if (goonix_hurd_begin_user (BUILD))
    die ("goonix_hurd_begin_user");
  start (small_builder);
  gather (small, 3);
  clock_gettime (CLOCK_MONOTONIC, &from);
  int result = end_listening (BUILD, "ending beside it", said, sizeof said);
  long seconds = seconds_since (&from);
  ok (result == 0, "another user's silent namespace does not stop the ending");
  ok (seconds <= 30, "the waits for its many tasks do not add up");
  ok (!alive (by_role (small, 3, "builder")->task)
      && !alive (by_role (small, 3, "running-task")->task)
      && !alive (by_role (small, 3, "idle-task")->task),
      "the build's processes are ended beside it");
  ok (alive (maker->task) && alive (member->task), "it is left alone");
  ok (strstr (said, "goonix: left alone") && strstr (said, name),
      "it is named as left alone");
  finish (small, 3);

  count_ports (&n0, &r0);
  ok (end_listening (BUILD, "ending beside it again", said, sizeof said) == 0,
      "it does not stop a second ending");
  count_ports (&n1, &r1);
  printf ("# %lu/%lu names, %lu/%lu references\n", n0, n1, r0, r1);
  ok (n0 == n1 && r0 == r1, "questions without answers keep no ports");
  kill (maker_pid, SIGUSR1);
  waitpid (maker_pid, NULL, 0);
  finish (them, 2);
}

/* A build-user process that the proc server cannot describe while its parent,
   which is not the build's, lives; the parent goes while it is waited for.  */
static void
check_coming_into_view (void)
{
  struct reported them[2];
  char said[1024];

  if (goonix_hurd_begin_user (BUILD))
    die ("goonix_hurd_begin_user");
  pid_t outer = start (root_over_build_child);
  gather (them, 2);
  pid_t helper = fork ();
  if (helper == 0)
    {
      sleep (3);
      kill (outer, SIGKILL);
      _exit (0);
    }
  int result = end_listening (BUILD, "ending while its parent goes", said,
                              sizeof said);
  ok (result == 0 && !alive (by_role (them, 2, "inner")->task),
      "one that comes into view while it is waited for is ended");
  ok (!alive (by_role (them, 2, "inner-member")->task),
      "and its namespace with it");
  waitpid (helper, NULL, 0);
  kill (outer, SIGKILL);
  waitpid (outer, NULL, 0);
  finish (them, 2);
}

static void
check_nested_namespaces (void)
{
  static const char *const all[] = {
    "builder", "member", "inner", "inner-member"
  };
  struct reported them[4];
  char text[1024];

  if (goonix_hurd_begin_user (BUILD))
    die ("goonix_hurd_begin_user");
  start (nesting_builder);
  gather (them, 4);
  ok (end_user (BUILD, "ending nested namespaces") == 0,
      "a build with namespaces within one another is ended");
  for (size_t i = 0; i < sizeof all / sizeof all[0]; i++)
    {
      snprintf (text, sizeof text, "%s of the nested ones has ended", all[i]);
      ok (!alive (by_role (them, 4, all[i])->task), text);
    }
  finish (them, 4);
}

/* The one case in which a process of the build stays out of sight: its maker
   has given up its ids while another build runs.  In the build's group it
   counts; the last build ended takes the maker.  */
static void
check_maker_without_ids (void)
{
  struct reported them[3];
  char said[2048], name[32];
  struct timespec from;

  if (goonix_hurd_begin_user (SECOND_BUILD)
      || goonix_hurd_begin_user (BUILD))
    die ("goonix_hurd_begin_user");
  start (builder_of_maker_without_ids);
  gather (them, 3);
  struct reported *maker = by_role (them, 3, "namespace-maker");
  struct reported *member = by_role (them, 3, "member");
  snprintf (name, sizeof name, " %d (no answer)", (int) member->pid);

  clock_gettime (CLOCK_MONOTONIC, &from);
  int result = end_listening (BUILD, "ending with a maker out of reach", said,
                              sizeof said);
  int err = errno;
  long seconds = seconds_since (&from);
  ok (result == -1 && err == EBUSY,
      "a silent process in the build's group counts as remaining");
  ok (seconds <= 180, "ending gives up within its limit");
  ok (strstr (said, "goonix: waiting: ") && strstr (said, name),
      "a line says what is still waited for");

  /* The user is given up; the other build ends last.  */
  if (goonix_hurd_forget_user (BUILD))
    die ("goonix_hurd_forget_user");
  result = end_listening (SECOND_BUILD, "ending the last build", said,
                          sizeof said);
  ok (result == 0 && !alive (maker->task),
      "the last build ended takes the maker");
  usleep (200000);
  ok (!alive (member->task), "and its namespace with it");
  finish (them, 3);
}

static void
check_namespaces (void)
{
  check_foreign_namespace ();
  check_coming_into_view ();
  check_nested_namespaces ();
  check_maker_without_ids ();
}

/* A chain of the build user's processes: each forks the next one and exits
   at once, so that a list of the processes and the questions about them
   never meet the same one.  The last one, after LEFTOVER more forks, stays.  */
static void
chain_steps (int leftover)
{
  pid_t next;
  while (leftover > 0)
    {
      next = fork ();
      if (next < 0)
        _exit (96);
      if (next > 0)
        _exit (0);
      leftover--;
    }
  sleep_forever ();
}

/* The head of one: it becomes the build user, forks the next one, and that
   one says a byte on FD before it goes on with FORKS_AFTER more forks.  */
static void
chain_started (int forks_after, int fd)
{
  if (setpgid (0, 0) || setgroups (0, NULL) || setgid (BUILD) || setuid (BUILD))
    _exit (98);
  pid_t next = fork ();
  if (next < 0)
    _exit (96);
  if (next > 0)
    _exit (0);
  if (write (fd, ".", 1) != 1)
    _exit (97);
  close (fd);
  chain_steps (forks_after);
}

/* A chain that ends: the last of PROCESSES says a byte on FD and exits.  */
static void
chain_ending (int processes, int fd)
{
  if (processes <= 1)
    {
      if (write (fd, ".", 1) != 1)
        _exit (97);
      return;
    }
  pid_t next = fork ();
  if (next < 0)
    _exit (96);
  if (next > 0)
    _exit (0);
  chain_ending (processes - 1, fd);
}

/* How long one fork in a chain takes, in nanoseconds.  */
static long
fork_time_ns (void)
{
  enum { PROCESSES = 8 };
  int done[2];
  struct timespec from, to;
  char byte;

  if (pipe (done))
    die ("pipe");
  clock_gettime (CLOCK_MONOTONIC, &from);
  pid_t head = fork ();
  if (head < 0)
    die ("fork");
  if (head == 0)
    {
      if (setgroups (0, NULL) || setgid (BUILD) || setuid (BUILD))
        _exit (98);
      chain_ending (PROCESSES, done[1]);
      _exit (0);
    }
  close (done[1]);
  struct pollfd in = { .fd = done[0], .events = POLLIN };
  if (poll (&in, 1, 10000) <= 0 || read (done[0], &byte, 1) != 1)
    die ("waiting for a chain to end");
  clock_gettime (CLOCK_MONOTONIC, &to);
  close (done[0]);
  waitpid (head, NULL, 0);
  long elapsed = (to.tv_sec - from.tv_sec) * 1000000000L
    + (to.tv_nsec - from.tv_nsec);
  return elapsed / (PROCESSES - 1);
}

/* Several chains of the build user at a time, ended while they run, over
   and over.  Each round nothing of the user may be left: a round that is
   taken as clean while one listed process has ended before its question
   would end the user's processes too early.  The one that stays at the end
   of each chain is made to appear after the two rounds a clean ending
   takes and before the third, so that a round which did not check what it
   lost fails here, and the ending that keeps the rounds (the code of
   before) still finds it.  */
static void
check_chains (void)
{
  enum { CHAINS = 4, ROUNDS = 50 };
  char text[160];
  long each = fork_time_ns ();
  int forks_after = (int) (12000000L / (each > 0 ? each : 1));
  if (forks_after < 1)
    forks_after = 1;
  if (forks_after > 200)
    forks_after = 200;
  printf ("# chains: %ld ns a fork, %d forks after the start, %d chains, %d rounds\n",
          each, forks_after, CHAINS, ROUNDS);

  for (int round = 0; round < ROUNDS; round++)
    {
      if (goonix_hurd_begin_user (BUILD))
        die ("goonix_hurd_begin_user");
      int started[2];
      if (pipe (started))
        die ("pipe");
      pid_t heads[CHAINS];
      for (int c = 0; c < CHAINS; c++)
        {
          pid_t head = fork ();
          if (head < 0)
            die ("fork");
          if (head == 0)
            chain_started (forks_after, started[1]);
          heads[c] = head;
        }
      close (started[1]);
      for (int c = 0; c < CHAINS; c++)
        {
          struct pollfd in = { .fd = started[0], .events = POLLIN };
          char byte;
          if (poll (&in, 1, 5000) <= 0 || read (started[0], &byte, 1) != 1)
            die ("waiting for the chains");
        }
      close (started[0]);
      for (int c = 0; c < CHAINS; c++)
        waitpid (heads[c], NULL, 0);

      int result = end_user (BUILD, "ending several chains");
      int seen = 0;
      for (int i = 0; i < 3 && !seen; i++, usleep (20000))
        seen += processes_of (BUILD);
      snprintf (text, sizeof text,
                "round %d: nothing of the build user is left by its chains",
                round + 1);
      ok (result == 0 && seen == 0, text);
      if (result != 0 || seen != 0)
        end_user (BUILD, "ending what the chains left");
    }
}

static void
run_settrans (const char *options, const char *node, const char *server,
              const char *argument)
{
  const char *settrans = getenv ("SETTRANS");
  const char *servers = getenv ("HURD_SERVERS");
  char path[512];
  char *argv[6];
  int n = 0, status;

  if (settrans == NULL)
    settrans = "settrans";
  argv[n++] = (char *) settrans;
  argv[n++] = (char *) options;
  argv[n++] = (char *) node;
  if (server != NULL)
    {
      snprintf (path, sizeof path, "%s/%s", servers ? servers : "/hurd",
                server);
      argv[n++] = path;
      if (argument != NULL)
        argv[n++] = (char *) argument;
    }
  argv[n] = NULL;
  pid_t pid = fork ();
  if (pid == 0)
    {
      execvp (settrans, argv);
      _exit (92);
    }
  if (pid < 0 || waitpid (pid, &status, 0) != pid || status != 0)
    {
      printf ("# settrans %s %s %s: status %d\n", options, node,
              server ? server : "", status);
      errno = EIO;
      die ("settrans");
    }
}

/* Whether a translator runs on NAME, asked without starting one.  */
static int
running (int dir, const char *name)
{
  struct stat st;
  int fd = openat (dir, name, O_NOTRANS | O_NOLINK);
  if (fd < 0 || fstat (fd, &st))
    die ("looking at a node");
  close (fd);
  return (st.st_mode & S_IATRANS) != 0;
}

static int forker_stop[2] = { -1, -1 };

/* Forks as fast as it can, as root: each child ends at once and is reaped,
   until the test closes the write end of the pipe.  */
static void
rapid_forker (void)
{
  close (forker_stop[1]);
  for (;;)
    {
      char byte;
      ssize_t got = read (forker_stop[0], &byte, 1);
      if (got == 0)
        _exit (0);
      if (got < 0 && errno != EAGAIN && errno != EWOULDBLOCK)
        _exit (94);
      pid_t child = fork ();
      if (child == 0)
        _exit (0);
      if (child < 0)
        _exit (95);
      int status;
      if (waitpid (child, &status, 0) != child || status != 0)
        _exit (96);
    }
}

static void
start_forkers (int nfork, pid_t *forkers)
{
  if (pipe (forker_stop) || fcntl (forker_stop[0], F_SETFL, O_NONBLOCK))
    die ("pipe");
  for (int i = 0; i < nfork; i++)
    forkers[i] = start (rapid_forker);
  usleep (200000);
}

static void
stop_forkers (int nfork, pid_t *forkers)
{
  close (forker_stop[1]);
  for (int i = 0; i < nfork; i++)
    waitpid (forkers[i], NULL, 0);
  close (forker_stop[0]);
  forker_stop[0] = forker_stop[1] = -1;
}

/* CALLS endings among fast forking root processes, with a quiet process of
   the user when WITH_USER is not 0.  Returns whether all returned 0 and the
   longest took at most LIMIT_NS, and prints the median and longest.  */
static int
busy_rounds (int calls, int with_user, long long limit_ns, const char *what)
{
  long long times[20];
  int good = 1;
  for (int i = 0; i < calls; i++)
    {
      pid_t builder = 0;
      if (with_user)
        {
          builder = start (quiet_builder);
          int ready = 0;
          for (int tries = 0; tries < 2000 && !ready; tries++)
            {
              uid_t owner;
              if (owner_of (builder, &owner) == 1 && owner == BUILD)
                ready = 1;
              else
                usleep (1000);
            }
          if (!ready)
            {
              printf ("# %s: quiet builder %d did not take the user's id\n",
                      what, i + 1);
              good = 0;
            }
        }
      int result;
      char diag[256] = "";
      times[i] = end_user_ns (BUILD, &result, diag, sizeof diag);
      if (result != 0)
        {
          good = 0;
          printf ("# %s: ending %d of %d returned %d: %s\n",
                  what, i + 1, calls, result, diag);
          if (builder != 0)
            kill (builder, SIGKILL);
        }
      if (builder != 0)
        waitpid (builder, NULL, 0);
    }
  print_times (what, times, calls);
  return good && times[calls - 1] <= limit_ns;
}

/* A busy system: root processes make short ones without pause while the
   ending is called.  A loss must not keep it from finishing within the
   second; when it stays busy it has to give up on losses after its limit
   and finish within five seconds.  HURD_BUILD_PROCESSES_FORKERS and
   HURD_BUILD_PROCESSES_CALLS change the count for measurements; the
   defaults are what runs.  */
static void
check_busy (void)
{
  enum { CALLS = 20, FORKERS = 4, STAY_CALLS = 5, STAY_FORKERS = 64 };
  int nfork = FORKERS, calls = CALLS;
  const char *s = getenv ("HURD_BUILD_PROCESSES_FORKERS");
  if (s != NULL && atoi (s) > 0)
    nfork = atoi (s);
  s = getenv ("HURD_BUILD_PROCESSES_CALLS");
  if (s != NULL && atoi (s) > 0 && atoi (s) <= CALLS)
    calls = atoi (s);
  if (nfork > 64)
    nfork = 64;

  pid_t forkers[64];
  start_forkers (nfork, forkers);
  ok (busy_rounds (calls, 0, 1000 * 1000000LL,
                   "busy, no process of the user, calls"),
      "ending among fast forking processes finishes within a second, "
      "without a process of the user");
  ok (busy_rounds (calls, 1, 1000 * 1000000LL,
                   "busy, one process of the user, calls"),
      "ending among fast forking processes finishes within a second, "
      "with one process of the user");
  stop_forkers (nfork, forkers);

  /* More forkers than processors: a loss in most rounds.  The call must
     stop asking again at once after LOST_LIMIT_MS and end with the pauses. */
  start_forkers (STAY_FORKERS, forkers);
  ok (busy_rounds (STAY_CALLS, 0, 5000 * 1000000LL,
                   "busy system, no process of the user, calls"),
      "ending among a system that stays busy finishes within five seconds, "
      "without a process of the user");
  ok (busy_rounds (STAY_CALLS, 1, 5000 * 1000000LL,
                   "busy system, one process of the user, calls"),
      "ending among a system that stays busy finishes within five seconds, "
      "with one process of the user");
  stop_forkers (STAY_FORKERS, forkers);
}

static void
make_file (int dir, const char *name)
{
  int fd = openat (dir, name, O_CREAT | O_EXCL | O_WRONLY, 0644);
  if (fd < 0 || close (fd))
    die (name);
}

static void
check_nodes (const char *where)
{
  static const struct { const char *name; const char *what; } translated[] = {
    { "passive", "a passive translator" },
    { "passive-of-user", "a passive translator on a build user's node" },
    { "active", "an active translator" },
    { "both", "a translator set and running" },
    { "firmlink", "a firmlink" },
    { "directory-passive", "a passive translator on a directory" },
    { "directory-active", "an active translator on a directory" },
  };
  enum { TRANSLATED = sizeof translated / sizeof translated[0] };
  char path[TRANSLATED][512], target[512], empty[512], text[160];
  int dir = open (where, O_RDONLY | O_DIRECTORY);
  if (dir < 0)
    die (where);

  snprintf (target, sizeof target, "%s/target", where);
  snprintf (empty, sizeof empty, "%s/empty", where);
  make_file (dir, "target");
  make_file (dir, "plain");
  if (mkdirat (dir, "empty", 0755) || mkdirat (dir, "directory", 0755)
      || symlinkat ("plain", dir, "link")
      || symlinkat ("nowhere", dir, "dangling"))
    die ("making nodes");
  for (int i = 0; i < TRANSLATED; i++)
    {
      snprintf (path[i], sizeof path[i], "%s/%s", where, translated[i].name);
      if (strncmp (translated[i].name, "directory-", 10) == 0)
        {
          if (mkdirat (dir, translated[i].name, 0755))
            die (translated[i].name);
        }
      else
        make_file (dir, translated[i].name);
    }
  if (fchownat (dir, "passive-of-user", BUILD, BUILD, AT_SYMLINK_NOFOLLOW))
    die ("chown");

  ok (goonix_hurd_plain_node (dir, "plain") == 0, "a plain file is plain");
  ok (goonix_hurd_plain_node (dir, "directory") == 0,
      "a directory is plain");
  ok (goonix_hurd_plain_node (dir, "link") == 0, "a symbolic link is plain");
  ok (goonix_hurd_plain_node (dir, "dangling") == 0,
      "a symbolic link to nothing is plain");
  ok (goonix_hurd_plain_node (dir, "missing") == -1 && errno == ENOENT,
      "a missing name is reported as missing");
  ok (goonix_hurd_plain_node (dir, "directory/x") == -1 && errno == EINVAL,
      "only a name in the directory is taken");

  run_settrans ("-p", path[0], "hello", NULL);
  run_settrans ("-p", path[1], "hello", NULL);
  run_settrans ("-a", path[2], "hello", NULL);
  run_settrans ("-ap", path[3], "hello", NULL);
  run_settrans ("-p", path[4], "firmlink", target);
  run_settrans ("-p", path[5], "firmlink", empty);
  run_settrans ("-a", path[6], "firmlink", empty);

  ok (running (dir, "active") && running (dir, "directory-active"),
      "the active translators run");
  for (int i = 0; i < TRANSLATED; i++)
    {
      int was = running (dir, translated[i].name);
      int result = goonix_hurd_plain_node (dir, translated[i].name);
      int err = errno;
      snprintf (text, sizeof text, "%s is not plain", translated[i].what);
      ok (result == -1 && err == EPERM, text);
      if (result != -1 || err != EPERM)
        printf ("# %s: %d, %s\n", translated[i].name, result, strerror (err));
      snprintf (text, sizeof text, "asking about %s starts nothing",
                translated[i].what);
      ok (running (dir, translated[i].name) == was, text);
    }

  unsigned long n0, r0, n1, r1;
  goonix_hurd_plain_node (dir, "passive");
  count_ports (&n0, &r0);
  for (int i = 0; i < 100; i++)
    {
      goonix_hurd_plain_node (dir, "plain");
      goonix_hurd_plain_node (dir, "passive");
      goonix_hurd_plain_node (dir, "missing");
    }
  count_ports (&n1, &r1);
  ok (n0 == n1 && r0 == r1, "asking about nodes keeps no ports");

  for (int i = 0; i < TRANSLATED; i++)
    {
      run_settrans ("-apgf", path[i], NULL, NULL);
      ok (goonix_hurd_plain_node (dir, translated[i].name) == 0,
          "a node is plain when its translator is taken off");
      if (unlinkat (dir, translated[i].name,
                    strncmp (translated[i].name, "directory-", 10) == 0
                    ? AT_REMOVEDIR : 0))
        {
          int err = errno;
          struct stat st;
          printf ("# removing %s failed, and it is %s there\n",
                  translated[i].name,
                  fstatat (dir, translated[i].name, &st, AT_SYMLINK_NOFOLLOW)
                  ? "no longer" : "still");
          errno = err;
          die (translated[i].name);
        }
    }
  if (unlinkat (dir, "target", 0) || unlinkat (dir, "plain", 0)
      || unlinkat (dir, "link", 0) || unlinkat (dir, "dangling", 0)
      || unlinkat (dir, "empty", AT_REMOVEDIR)
      || unlinkat (dir, "directory", AT_REMOVEDIR))
    die ("removing nodes");
  close (dir);
}

int
main (int argc, char **argv)
{
  if (argc == 2 && strcmp (argv[1], "--sleep") == 0)
    sleep_forever ();
  if (argc != 2)
    {
      fputs ("usage: hurd-build-processes DIRECTORY\n", stderr);
      return 2;
    }
  self = argv[0];
  setvbuf (stdout, NULL, _IONBF, 0);
  signal (SIGALRM, timed_out);
  alarm (900);
  /* Bound before a thread without the C library's set-up calls it.  */
  thread_switch (MACH_PORT_NULL, SWITCH_OPTION_NONE, 0);
  if (pipe (reports) || pipe (heartbeats) || pipe (complaints)
      || fcntl (heartbeats[0], F_SETFL, O_NONBLOCK)
      || fcntl (heartbeats[1], F_SETFL, O_NONBLOCK)
      || fcntl (complaints[0], F_SETFL, O_NONBLOCK))
    die ("pipe");

  check_processes ();
  check_group ();
  check_namespaces ();
  check_chains ();
  check_busy ();
  check_nodes (argv[1]);

  printf ("1..%d\n", cases);
  return failures != 0;
}
