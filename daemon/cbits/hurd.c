/* goonix: the Hurd's part of running builds.

   goonix_hurd_begin_user (UID), before a build as user UID, notes the tasks
   that there are.  goonix_hurd_end_user (UID, DIAG, DIAG_LEN) ends every
   process of UID, and, where the first call was made, the tasks without an
   owner that have appeared since: nothing tells whose those are, so they are
   the build's when no other build is noted.  goonix_hurd_forget_user drops
   what was noted for a user that will not be ended again.
   goonix_hurd_end_group does the ending for a builder without a user of its
   own, by its process group.  goonix_hurd_plain_node tells a node without a
   translator from one with, and goonix_hurd_drop_translator takes one off.

   A call goes in rounds.  A round lists the system's pids, asks the proc
   server about each, ends those of UID, and ends tasks without an owner
   when no other build is noted.  The list is made from the kernel's tasks,
   and a task of the user is only made by a task of the user.  So a round
   which found none of the user's, left nothing pending, quiet or unasked,
   and lost no process proves that the user had none left at the time of
   its list.  Two such rounds in a row end the call: a setuid exec changes
   a pid's task and owner under the same id, and the second round asks
   again and sees it.

   A process is lost when no round before had asked it and found it dead
   or somebody else's, and between the list and its question it ends or
   its task changes.  Such a process may have made a child of the user
   since; the round proves nothing, and is asked again at once.  A process
   asked before and found dead or somebody else's cannot have made a child
   of the user since, and is no loss now.  A round with losses only counts
   for nothing; it does not take back what an earlier round proved.  After
   LOST_LIMIT_MS of the call a loss is no loss any more and the three clean
   rounds with their pauses count, as before: that is what is left of the
   old rule, and it cannot see a chain that forks between the list and the
   question.  An answer which changes between a pid's two questions counts
   as one found.

   When a round found the user's processes, asked one again later or heard
   no answer from one, or waited for an owner, the call takes three clean
   rounds in a row with a pause between them; the pauses stay until that is
   so, for the processes just ended need a while to go.

   A process is UID's when the proc server says that UID owns it: one that has
   taken another effective user through a setuid program is that user's.  All
   of this is done as root, without changing user.

   Any process may make a task namespace, and what the proc server says about
   the tasks in it comes from whoever reads that namespace's port, who may
   answer anything or nothing.  The namespaces that UID's processes make end
   with those processes, and about its makers the proc server answers itself.
   So a process that does not answer, and is in no process group that UID
   has been seen in, is in a namespace of somebody else's, and is left
   alone.  What escapes by that: a process whose maker has passed to another
   user through a setuid program, or has given up its user ids while another
   build is noted, when it has left the group or nothing else of UID was in
   the group any more.

   The groups are learned anew by each call, so one that follows a failed one
   does not count such a process: a caller has to keep the failure.  The
   daemon keeps it for as long as it runs; started anew, it finds the group
   without anything of UID's and gives the user out again.  */

#ifdef __GNU__
#define _GNU_SOURCE 1
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <hurd.h>
#include <hurd/fs.h>
#include <hurd/process.h>
#include <hurd/process_request.h>
#include <mach.h>

/* How long ending goes on before it is given up, not counting the waits for
   answers which did not come, and when a line says what is still waited for;
   how long nothing from the proc server makes a question unanswered, at first
   and once one has been; how long after the last process of the user that
   could be seen one that does not answer is waited for before it is left
   alone; how long a new task without an owner and without a thread that can
   run is left to get an owner; how long a call that keeps losing processes
   asks again at once before a loss counts no more; how many rounds in a row
   have to find nothing; the pause between rounds.  */
#define END_LIMIT_MS 120000
#define LOST_LIMIT_MS 2000
#define NOTICE_MS 10000
#define ANSWER_MS 1000
#define NEXT_ANSWER_MS 50
#define SILENT_MS 5000
#define ADOPT_MS 15000
#define CLEAN_ROUNDS 3
#define ROUND_PAUSE_US 10000

struct pids { pid_t *v; size_t n, cap; };
struct tasks { task_t *v; size_t n, cap; };
struct waiting { task_t task; pid_t pid; long long since; unsigned round; };
struct pending { struct waiting *v; size_t n, cap; };
struct note { char *text; size_t len, used; };
/* A process about which no answer came: its task, when it was last asked, and
   how many had been ended by then.  */
struct silent { task_t task; pid_t pid; long long asked; size_t after; };
struct silents { struct silent *v; size_t n, cap; };

/* What the proc server says about a process.  */
struct answer { int state; uid_t owner; pid_t ppid; };

/* The tasks there were before the build of user UID.  */
struct baseline
{
  struct baseline *next;
  uid_t uid;
  struct tasks tasks;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct baseline *baselines;  /* of the builds that are running */
static int ending;                  /* calls of end_user under way */

static int
grow (void **v, size_t *cap, size_t want, size_t size)
{
  if (want <= *cap)
    return 0;
  size_t bigger = *cap ? *cap : 64;
  while (bigger < want)
    bigger *= 2;
  void *moved = reallocarray (*v, bigger, size);
  if (moved == NULL)
    return -1;
  *v = moved;
  *cap = bigger;
  return 0;
}

static void
release (mach_port_t port)
{
  if (MACH_PORT_VALID (port))
    mach_port_deallocate (mach_task_self (), port);
}

__attribute__ ((format (printf, 2, 3)))
static void
say (struct note *note, const char *format, ...)
{
  if (note->used >= note->len)
    return;
  va_list args;
  va_start (args, format);
  int n = vsnprintf (note->text + note->used, note->len - note->used,
                     format, args);
  va_end (args);
  if (n > 0)
    note->used += n;
}

static long long
now_ms (void)
{
  struct timespec t;
  clock_gettime (CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000LL + t.tv_nsec / 1000000;
}

/* The ids of all processes.  The proc server takes in every task that the
   kernel has before it answers, so none is left out for not having been
   reported to it.  */
static error_t
list_pids (process_t proc, struct pids *pids)
{
  pid_t buffer[256], *got;
  mach_msg_type_number_t len;
  error_t err;

  do
    {
      got = buffer;
      len = sizeof buffer / sizeof buffer[0];
      err = proc_getallpids (proc, &got, &len);
    }
  while (err == EINTR);
  if (err)
    return err;

  if (grow ((void **) &pids->v, &pids->cap, len, sizeof *pids->v))
    err = ENOMEM;
  else
    {
      memcpy (pids->v, got, len * sizeof *got);
      pids->n = len;
    }
  if (got != buffer)
    vm_deallocate (mach_task_self (), (vm_address_t) got, len * sizeof *got);
  return err;
}

/* The data of the typed item at *AT, in a message that ends at END, and its
   length in *LENGTH; *AT moves past it.  NULL when there is none.  */
static const char *
next_item (const char **at, const char *end, size_t *length)
{
  const mach_msg_type_t *type = (const mach_msg_type_t *) *at;
  const size_t align = __alignof__ (uintptr_t);
  const char *data;

  if (end - *at < (ptrdiff_t) sizeof (mach_msg_type_long_t))
    return NULL;
  if (type->msgt_longform)
    {
      const mach_msg_type_long_t *longer
        = (const mach_msg_type_long_t *) type;
      *length = ((size_t) longer->msgtl_number * longer->msgtl_size + 7) / 8;
      *at += sizeof *longer;
    }
  else
    {
      *length = ((size_t) type->msgt_number * type->msgt_size + 7) / 8;
      *at += sizeof *type;
    }
  if (type->msgt_inline)
    {
      data = *at;
      *at += (*length + align - 1) & ~(align - 1);
    }
  else
    {
      data = *(const char *const *) *at;
      *at += sizeof data;
    }
  return data;
}

/* The answer to proc_getprocinfo_request in MESSAGE.  */
static error_t
read_answer (const mach_msg_header_t *message, struct answer *answer)
{
  const char *at = (const char *) (message + 1);
  const char *end = (const char *) message + message->msgh_size;
  const char *data;
  size_t length;
  kern_return_t code;
  struct procinfo pi;

  if (message->msgh_id != MIG_RPC_REPLY_ID_PROC_GETPROCINFO_REQUEST)
    return MIG_SERVER_DIED;     /* The question was dropped unanswered.  */
  data = next_item (&at, end, &length);
  if (data == NULL || length != sizeof code)
    return EGRATUITOUS;
  memcpy (&code, data, sizeof code);
  if (code)
    return code;
  if (next_item (&at, end, &length) == NULL)    /* the flags */
    return EGRATUITOUS;
  data = next_item (&at, end, &length);
  if (data == NULL || length < sizeof pi)
    return EGRATUITOUS;
  memcpy (&pi, data, sizeof pi);
  answer->state = pi.state;
  answer->owner = pi.owner;
  answer->ppid = pi.ppid;
  return 0;
}

static void
drop_right (mach_port_t name, mach_port_right_t right)
{
  if (MACH_PORT_VALID (name))
    mach_port_mod_refs (mach_task_self (), name, right, -1);
}

/* A right to PID's task, or MACH_PORT_NULL when it has none any more: a
   process keeps its id until its parent has waited for it.  */
static error_t
task_of (process_t proc, pid_t pid, task_t *task)
{
  error_t err;

  do
    {
      *task = MACH_PORT_NULL;
      err = proc_pid2task (proc, pid, task);
    }
  while (err == EINTR);
  if (err)
    {
      *task = MACH_PORT_NULL;
      return err == ESRCH ? 0 : err;
    }
  if (!MACH_PORT_VALID (*task))
    *task = MACH_PORT_NULL;
  return 0;
}

/* Whether TASK has a thread that is not suspended.  A task that fork, exec or
   the start of a translator is still setting up has none: it gets its owner
   before its first thread is resumed.  */
static int
can_run (task_t task)
{
  struct task_basic_info of_task;
  mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
  thread_t *threads;
  mach_msg_type_number_t n, i;
  int runs = 0;

  if (task_info (task, TASK_BASIC_INFO, (task_info_t) &of_task, &count)
      || of_task.suspend_count > 0
      || task_threads (task, &threads, &n))
    return 0;
  for (i = 0; i < n; i++)
    {
      struct thread_basic_info of_thread;
      count = THREAD_BASIC_INFO_COUNT;
      if (!thread_info (threads[i], THREAD_BASIC_INFO,
                        (thread_info_t) &of_thread, &count)
          && of_thread.suspend_count == 0)
        runs = 1;
      release (threads[i]);
    }
  vm_deallocate (mach_task_self (), (vm_address_t) threads,
                 n * sizeof *threads);
  return runs;
}

/* Send rights to one task have one name here as long as one of them is held,
   so a task in TASKS is told by it.  */
static int
held (const struct tasks *tasks, task_t task)
{
  for (size_t i = 0; i < tasks->n; i++)
    if (tasks->v[i] == task)
      return 1;
  return 0;
}

static int
listed (const struct pids *pids, pid_t pid)
{
  for (size_t i = 0; i < pids->n; i++)
    if (pids->v[i] == pid)
      return 1;
  return 0;
}

/* PID was asked and is not the user's: dead, or somebody else's.  It goes
   into NOW, what the next round knows.  */
static void
remember (struct pids *now, pid_t pid)
{
  if (!listed (now, pid)
      && !grow ((void **) &now->v, &now->cap, now->n + 1, sizeof *now->v))
    now->v[now->n++] = pid;
}

/* PID has just been found dead: gone at its question, without a task, or
   with another task than the one that was noted.  It is a loss only if the
   round before did not ask it and find it dead or somebody else's: such a
   one cannot have made a child of the user since.  The same number for
   another process between two rounds needs 30000 new processes in that
   time.  */
static void
found_dead (struct pids *known, struct pids *now, pid_t pid, int *lost)
{
  if (!listed (known, pid))
    *lost = 1;
  remember (now, pid);
}

static void
drop_baseline (struct baseline *baseline)
{
  if (baseline == NULL)
    return;
  for (size_t i = 0; i < baseline->tasks.n; i++)
    release (baseline->tasks.v[i]);
  free (baseline->tasks.v);
  free (baseline);
}

/* Take UID's baseline out of the list; the lock is held.  */
static struct baseline *
take_baseline (uid_t uid)
{
  for (struct baseline **at = &baselines; *at != NULL; at = &(*at)->next)
    if ((*at)->uid == uid)
      {
        struct baseline *found = *at;
        *at = found->next;
        return found;
      }
  return NULL;
}

/* Whether UID has a baseline in the list; the lock is held.  */
static int
noted (uid_t uid)
{
  for (const struct baseline *at = baselines; at != NULL; at = at->next)
    if (at->uid == uid)
      return 1;
  return 0;
}

/* Whether TASK is still PID's.  */
static int
same_task (process_t proc, pid_t pid, task_t task)
{
  task_t now;
  if (task_of (proc, pid, &now))
    return 0;
  release (now);
  return now == task;
}

/* Receive on PORT into MESSAGE within WAIT_MS.  The caller's signals may
   interrupt the wait again and again, so the time that is left is worked out
   here.  */
static mach_msg_return_t
receive (mach_port_t port, mach_msg_header_t *message, mach_msg_size_t size,
         int wait_ms)
{
  long long until = now_ms () + wait_ms;
  mach_msg_return_t got;

  do
    {
      long long left = until - now_ms ();
      got = mach_msg (message,
                      MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_INTERRUPT,
                      0, size, port, left > 0 ? left : 0, MACH_PORT_NULL);
    }
  while (got == MACH_RCV_INTERRUPTED);
  return got;
}

/* What the proc server says about PID; ESRCH when there is no such process,
   or one that has ended.  For a process in a task namespace the proc server
   asks that namespace's own server, which need not answer, so the question is
   sent as a request: ETIMEDOUT when nothing has come for WAIT_MS, the proc
   server has then answered a later question, and nothing has come for WAIT_MS
   again.  With no flags set PID's process is sent nothing.  */
static error_t
ask (process_t proc, pid_t pid, int wait_ms, struct answer *answer)
{
  union
  {
    mach_msg_header_t head;
    char bytes[8192];
  } message;
  mach_port_t reply;
  error_t err;

  err = mach_port_allocate (mach_task_self (), MACH_PORT_RIGHT_RECEIVE,
                            &reply);
  if (err)
    return err;
  err = proc_getprocinfo_request (proc, reply, pid, 0);
  if (!err)
    err = receive (reply, &message.head, sizeof message, wait_ms);
  if (err == MACH_RCV_TIMED_OUT)
    {
      task_t own;
      if (!task_of (proc, getpid (), &own))
        release (own);
      err = receive (reply, &message.head, sizeof message, wait_ms);
    }
  if (err == MACH_RCV_TIMED_OUT)
    err = ETIMEDOUT;
  else if (!err)
    {
      err = read_answer (&message.head, answer);
      mach_msg_destroy (&message.head);
    }
  /* An answer that comes later has nowhere to go and is dropped.  */
  drop_right (reply, MACH_PORT_RIGHT_RECEIVE);
  return err;
}

static struct silent *
find_silent (const struct silents *silent, pid_t pid)
{
  for (size_t i = 0; i < silent->n; i++)
    if (silent->v[i].pid == pid)
      return &silent->v[i];
  return NULL;
}

static void
drop_silent (struct silents *silent, struct silent *gone)
{
  release (gone->task);
  *gone = silent->v[--silent->n];
}

static int
refused (uid_t uid)
{
  return uid == 0 || uid == getuid () || uid == geteuid ();
}

/* Before a build as UID: note the tasks there are, which the matching
   goonix_hurd_end_user never takes for the build's.  0, or -1 with errno.  */
int
goonix_hurd_begin_user (uid_t uid)
{
  if (refused (uid))
    {
      errno = EPERM;
      return -1;
    }

  struct baseline *baseline = calloc (1, sizeof *baseline);
  if (baseline == NULL)
    return -1;
  baseline->uid = uid;

  process_t proc = getproc ();
  struct pids pids = { 0 };
  error_t err = list_pids (proc, &pids);
  for (size_t i = 0; !err && i < pids.n; i++)
    {
      task_t task;
      err = task_of (proc, pids.v[i], &task);
      if (err || task == MACH_PORT_NULL)
        continue;
      struct tasks *tasks = &baseline->tasks;
      if (grow ((void **) &tasks->v, &tasks->cap, tasks->n + 1,
                sizeof *tasks->v))
        {
          release (task);
          err = ENOMEM;
        }
      else
        tasks->v[tasks->n++] = task;
    }
  free (pids.v);
  release (proc);
  if (err)
    {
      drop_baseline (baseline);
      errno = err;
      return -1;
    }

  pthread_mutex_lock (&lock);
  struct baseline *old = take_baseline (uid);
  baseline->next = baselines;
  baselines = baseline;
  pthread_mutex_unlock (&lock);
  drop_baseline (old);
  return 0;
}

/* TASK, process PID, has no owner and cannot run: keep it in PENDING to see
   whether it gets one.  The reference to TASK is taken over.  */
static void
await_owner (struct pending *pending, task_t task, pid_t pid, unsigned round,
             int may_add)
{
  for (size_t i = 0; i < pending->n; i++)
    if (pending->v[i].task == task)
      {
        pending->v[i].round = round;
        release (task);
        return;
      }
  if (!may_add
      || grow ((void **) &pending->v, &pending->cap, pending->n + 1,
               sizeof *pending->v))
    {
      release (task);
      return;
    }
  pending->v[pending->n++] = (struct waiting) { task, pid, now_ms (), round };
}

static int
upwards (const void *a, const void *b)
{
  return *(const pid_t *) a - *(const pid_t *) b;
}

static int
downwards (const void *a, const void *b)
{
  return upwards (b, a);
}

/* Say once that the ending takes long, with what NOTE says is left.  */
static void
notice (int *told, long long start, const struct note *note)
{
  if (!*told && now_ms () - start >= NOTICE_MS)
    {
      *told = 1;
      dprintf (STDERR_FILENO, "goonix: waiting: %s\n", note->text);
    }
}

static int
end_processes (uid_t uid, const struct baseline *before, struct note *note)
{
  process_t proc = getproc ();
  pid_t self = getpid ();
  struct pids pids = { 0 };
  struct pids ended = { 0 };    /* for the parent of a task without owner */
  struct pids groups = { 0 };   /* the process groups the user has been in */
  struct pids known = { 0 };    /* pids the round before asked and found
                                   dead or somebody else's */
  struct pids known_now = { 0 }; /* pids this round asked and found dead
                                    or somebody else's */
  struct pending pending = { 0 };
  struct silents silent = { 0 };
  long long start = now_ms ();
  long long last_seen = start;  /* when one of the user's was last seen */
  long long unanswered = 0;     /* time spent on questions without answer */
  int wait_ms = ANSWER_MS;
  unsigned round = 0;
  int clean = 0, found = 0, told = 0, result = -1;
  int plain = 0;        /* rounds in a row that proved the user has none */
  int slow = 0;         /* a round found or waited for the user's: the pauses stay */

  for (;;)
    {
      int found_before = found;
      int lost = 0;       /* a process no round knew was lost since the list */
      found = 0;                /* those that are seen to be the user's */
      round++;
      note->used = 0;
      say (note, "processes of user %u remain:", (unsigned) uid);

      error_t err = list_pids (proc, &pids);
      if (err)
        {
          say (note, " cannot list them: %s", strerror (err));
          break;
        }
      /* One at a time, parents before their children the first time: the
         maker of a build's namespace is ended before anything in it is asked
         about, and no question is left waiting there.  After that the newest
         first, which are the ones to fork and exit before their turn.  */
      qsort (pids.v, pids.n, sizeof *pids.v,
             round == 1 ? upwards : downwards);

      /* A task without an owner is only known to be this build's when no
         other build is noted or being ended.  */
      pthread_mutex_lock (&lock);
      int unowned_too = before != NULL && baselines == NULL && ending == 1;
      pthread_mutex_unlock (&lock);

      for (size_t i = 0; i < pids.n; i++)
        {
          pid_t pid = pids.v[i];
          struct answer answer, again;
          task_t task;
          pid_t group;

          if (pid <= 1 || pid == self)
            continue;

          /* One that did not answer is asked again only when that may have
             changed: when the ending of others is through, and once more
             before it is left alone.  */
          long long when = now_ms ();
          struct silent *quiet = find_silent (&silent, pid);
          if (quiet != NULL && !same_task (proc, pid, quiet->task))
            {
              drop_silent (&silent, quiet);
              quiet = NULL;
            }
          if (quiet != NULL
              && !(found_before == 0 && quiet->after != ended.n)
              && !(when - last_seen >= SILENT_MS
                   && quiet->asked < last_seen + SILENT_MS))
            continue;

          err = ask (proc, pid, wait_ms, &answer);
          if (err == ETIMEDOUT && !task_of (proc, pid, &task))
            {
              wait_ms = NEXT_ANSWER_MS;
              unanswered += now_ms () - when;
              if (task == MACH_PORT_NULL)
                {
                  found_dead (&known, &known_now, pid, &lost);
                  continue;
                }
              if (quiet != NULL)
                {
                  release (task);
                  quiet->asked = when;
                  quiet->after = ended.n;
                }
              else if (!grow ((void **) &silent.v, &silent.cap, silent.n + 1,
                              sizeof *silent.v))
                silent.v[silent.n++]
                  = (struct silent) { task, pid, when, ended.n };
              else
                {
                  release (task);
                  found++;
                }
              continue;
            }
          if (quiet != NULL)
            drop_silent (&silent, quiet);
          if (err == ESRCH)
            {
              found_dead (&known, &known_now, pid, &lost);
              continue;
            }
          if (err)
            {
              found++;
              say (note, " %d (%s)", (int) pid, strerror (err));
              continue;
            }

          int owned = !(answer.state & PI_NOTOWNED);
          if (owned
              ? answer.owner != uid
              : !unowned_too || !(answer.ppid == 1
                                  || listed (&ended, answer.ppid)))
            {
              /* Asked and not the user's: no loss if it is gone next time. */
              remember (&known_now, pid);
              continue;
            }

          /* The group, of which the proc server never asks another.  */
          if (owned && !proc_getpgrp (proc, pid, &group)
              && !listed (&groups, group)
              && !grow ((void **) &groups.v, &groups.cap, groups.n + 1,
                        sizeof *groups.v))
            groups.v[groups.n++] = group;

          err = task_of (proc, pid, &task);
          if (err)
            {
              found++;
              say (note, " %d (%s)", (int) pid, strerror (err));
              continue;
            }
          if (task == MACH_PORT_NULL)
            {
              found_dead (&known, &known_now, pid, &lost);
              continue;
            }
          if (!owned && held (&before->tasks, task))
            {
              /* Not this build's, and asked: no loss if it is gone next time. */
              release (task);
              remember (&known_now, pid);
              continue;
            }

          /* The id may have passed to another process before the task was
             got.  TASK is that of the process first asked about, or dead,
             when the id still answers as it did.  */
          err = ask (proc, pid, wait_ms, &again);
          if (err
              || (!(again.state & PI_NOTOWNED)) != owned
              || (owned
                  ? again.owner != uid
                  : !(again.ppid == 1 || listed (&ended, again.ppid))))
            {
              release (task);
              if (err == ESRCH)
                found_dead (&known, &known_now, pid, &lost);
              else
                {
                  found++;
                  say (note, " %d (changing)", (int) pid);
                }
              continue;
            }

          if (!owned && !can_run (task))
            {
              await_owner (&pending, task, pid, round, clean == 0);
              continue;
            }

          /* A task that has died meanwhile makes this fail, and harms
             nothing; the next round looks again.  */
          task_terminate (task);
          release (task);
          found++;
          say (note, " %d (%s)", (int) pid, owned ? "owned" : "no owner");
          if (!grow ((void **) &ended.v, &ended.cap, ended.n + 1,
                     sizeof *ended.v))
            ended.v[ended.n++] = pid;
        }

      /* Drop the tasks that have got an owner or have gone; end those that
         have had long enough.  */
      size_t kept = 0;
      for (size_t i = 0; i < pending.n; i++)
        {
          struct waiting waiting = pending.v[i];
          if (waiting.round != round)
            release (waiting.task);
          else if (now_ms () - waiting.since >= ADOPT_MS)
            {
              task_terminate (waiting.task);
              release (waiting.task);
              found++;
              say (note, " %d (no owner)", (int) waiting.pid);
            }
          else
            {
              say (note, " %d (no owner yet)", (int) waiting.pid);
              pending.v[kept++] = waiting;
            }
        }
      pending.n = kept;
      if (found || pending.n)
        last_seen = now_ms ();

      /* One that does not answer counts when it is in a group the user has
         been in: it is the user's, whosever namespace it is in.  Any other is
         in a namespace of somebody else's, since the namespaces the user's
         processes make end with them.  */
      int unheard = 0, unasked = 0;
      for (size_t i = 0; i < silent.n;)
        {
          struct silent *quiet = &silent.v[i];
          pid_t group;
          if (!listed (&pids, quiet->pid)
              || !same_task (proc, quiet->pid, quiet->task))
            {
              pid_t gone = quiet->pid;
              drop_silent (&silent, quiet);
              found_dead (&known, &known_now, gone, &lost);
              continue;
            }
          if (!proc_getpgrp (proc, quiet->pid, &group)
              && listed (&groups, group))
            {
              unheard++;
              say (note, " %d (no answer)", (int) quiet->pid);
            }
          if (quiet->asked < last_seen + SILENT_MS)
            unasked++;
          i++;
        }

      /* What this round asked and found dead or somebody else's is what
         the next round knows.  */
      struct pids earlier = known;
      known = known_now;
      known_now = earlier;
      known_now.n = 0;

      /* A lost process (gone at its question, lost its task, or a
         different answer) makes the round prove nothing; one that found,
         heard or waited for the user's keeps the clean rounds with their
         pauses, as does a quiet or unasked one.  A round with losses only
         counts for nothing, and does not take back what an earlier round
         proved: it leaves CLEAN and PLAIN as they are and is repeated at
         once.  The header says the rest.  */
      /* A system that stays busy cannot keep a call proving nothing for
         ever: after LOST_LIMIT_MS a loss is no loss any more and the three
         clean rounds with their pauses count, as before.  */
      if (lost && now_ms () - start >= LOST_LIMIT_MS)
        {
          lost = 0;
          slow = 1;
        }
      int proved = !found && !unheard && !lost && pending.n == 0
        && silent.n == 0 && unasked == 0;
      int lost_only = lost && !found && !unheard && pending.n == 0
        && silent.n == 0;
      if (!proved && !lost_only)
        slow = 1;
      if (!lost_only)
        {
          plain = proved && !slow ? plain + 1 : 0;
          clean = found || unheard || lost ? 0 : clean + 1;
        }
      if ((proved && !slow && plain >= 2)
          || (clean >= CLEAN_ROUNDS && pending.n == 0 && unasked == 0))
        {
          result = 0;
          break;
        }
      if (now_ms () - start - unanswered >= END_LIMIT_MS
          && (found || unheard || pending.n))
        break;
      notice (&told, start, note);
      if (!(lost_only || (proved && !slow)))
        usleep (ROUND_PAUSE_US);
    }

  if (result == 0 && silent.n > 0)
    {
      char text[512] = "";
      struct note left = { text, sizeof text, 0 };
      for (size_t i = 0; i < silent.n; i++)
        say (&left, " %d", (int) silent.v[i].pid);
      dprintf (STDERR_FILENO, "goonix: left alone, no answer about:%s\n", text);
    }

  for (size_t i = 0; i < pending.n; i++)
    release (pending.v[i].task);
  for (size_t i = 0; i < silent.n; i++)
    release (silent.v[i].task);
  free (silent.v);
  free (groups.v);
  free (pending.v);
  free (ended.v);
  free (known.v);
  free (known_now.v);
  free (pids.v);
  release (proc);
  return result;
}

/* End every process of user UID and, when goonix_hurd_begin_user (UID) was
   called, the tasks without an owner that have appeared since.  0 when none
   is left, but for those in somebody else's namespace, named on standard
   error; -1, with errno set and DIAG saying which, when some remain.  It is
   refused for root and for the caller's own user.  */
int
goonix_hurd_end_user (uid_t uid, char *diag, size_t diag_len)
{
  char text[1024] = "";
  struct note note = { text, sizeof text, 0 };

  if (diag_len > 0)
    diag[0] = '\0';
  if (refused (uid))
    {
      if (diag_len > 0)
        snprintf (diag, diag_len, "not ending the processes of user %u",
                  (unsigned) uid);
      errno = EPERM;
      return -1;
    }

  pthread_mutex_lock (&lock);
  struct baseline *before = take_baseline (uid);
  ending++;
  pthread_mutex_unlock (&lock);

  int result = end_processes (uid, before, &note);

  pthread_mutex_lock (&lock);
  ending--;
  /* Keep what was noted for another try.  */
  if (result && before != NULL && !noted (uid))
    {
      before->next = baselines;
      baselines = before;
      before = NULL;
    }
  pthread_mutex_unlock (&lock);
  drop_baseline (before);

  if (result)
    {
      if (diag_len > 0)
        snprintf (diag, diag_len, "%s", text);
      errno = EBUSY;
    }
  return result;
}

/* Drop what goonix_hurd_begin_user noted for UID, which is not going to be
   ended again: after a failed goonix_hurd_end_user it is kept, and would
   stand for a running build.  0.  */
int
goonix_hurd_forget_user (uid_t uid)
{
  pthread_mutex_lock (&lock);
  struct baseline *gone = take_baseline (uid);
  pthread_mutex_unlock (&lock);
  drop_baseline (gone);
  return 0;
}

/* The members of process group GROUP, none when there is no such group.  The
   proc server asks a task namespace's server only when the group's leader is
   in that namespace, which a builder is not.  */
static error_t
list_group (process_t proc, pid_t group, struct pids *pids)
{
  pid_t buffer[256], *got;
  mach_msg_type_number_t len;
  error_t err;

  pids->n = 0;
  do
    {
      got = buffer;
      len = sizeof buffer / sizeof buffer[0];
      err = proc_getpgrppids (proc, group, &got, &len);
    }
  while (err == EINTR);
  if (err)
    return err == ESRCH ? 0 : err;

  if (grow ((void **) &pids->v, &pids->cap, len, sizeof *pids->v))
    err = ENOMEM;
  else if (len > 0)
    {
      memcpy (pids->v, got, len * sizeof *got);
      pids->n = len;
    }
  if (got != buffer)
    vm_deallocate (mach_task_self (), (vm_address_t) got, len * sizeof *got);
  return err;
}

/* End what is left of process group GROUP, which a builder running as the
   daemon's own user led, and wait until it is gone.  The proc server says who
   is in the group, and ending takes the task alone: the files under /proc/PID
   cannot be read for every process.  0 when none is left; -1, with errno set
   and DIAG saying which, when some remain.  It is refused for the caller's
   own group.  */
int
goonix_hurd_end_group (pid_t group, char *diag, size_t diag_len)
{
  char text[1024] = "";
  struct note note = { text, sizeof text, 0 };

  if (diag_len > 0)
    diag[0] = '\0';
  if (group <= 1 || group == getpgrp ())
    {
      if (diag_len > 0)
        snprintf (diag, diag_len, "refusing to kill process group %d",
                  (int) group);
      errno = EPERM;
      return -1;
    }

  process_t proc = getproc ();
  pid_t self = getpid ();
  struct pids first = { 0 }, then = { 0 };
  struct tasks tasks = { 0 };
  long long start = now_ms ();
  int clean = 0, told = 0, result = -1;

  for (;;)
    {
      int found = 0;
      note.used = 0;
      say (&note, "processes of group %d remain:", (int) group);

      /* The members, their tasks, and the members again: a task got in
         between is its member's, or dead, when the id is still listed.  */
      error_t err = list_group (proc, group, &first);
      if (!err && grow ((void **) &tasks.v, &tasks.cap, first.n,
                        sizeof *tasks.v))
        err = ENOMEM;
      tasks.n = 0;
      for (size_t i = 0; !err && i < first.n; i++)
        {
          task_t task = MACH_PORT_NULL;
          if (first.v[i] != self)
            err = task_of (proc, first.v[i], &task);
          tasks.v[tasks.n++] = task;
        }
      if (!err)
        err = list_group (proc, group, &then);

      for (size_t i = 0; i < tasks.n; i++)
        {
          if (!err && tasks.v[i] != MACH_PORT_NULL
              && listed (&then, first.v[i]))
            {
              task_terminate (tasks.v[i]);
              found++;
              say (&note, " %d", (int) first.v[i]);
            }
          release (tasks.v[i]);
        }
      if (err)
        {
          say (&note, " cannot tell: %s", strerror (err));
          break;
        }
      /* One that has appeared meanwhile is looked at next time.  */
      for (size_t i = 0; i < then.n; i++)
        if (!listed (&first, then.v[i]))
          found++;

      clean = found ? 0 : clean + 1;
      if (clean >= CLEAN_ROUNDS)
        {
          result = 0;
          break;
        }
      if (now_ms () - start >= END_LIMIT_MS)
        break;
      notice (&told, start, &note);
      usleep (ROUND_PAUSE_US);
    }

  free (tasks.v);
  free (first.v);
  free (then.v);
  release (proc);
  if (result)
    {
      if (diag_len > 0)
        snprintf (diag, diag_len, "%s", text);
      errno = EBUSY;
    }
  return result;
}

/* Whether NAME, one name in the directory open on DIRFD, has no translator,
   neither one set nor one running: 0, or -1 with EPERM when it has.  Asking
   starts and follows nothing.  It says nothing of the node's type: opening a
   FIFO or a device starts a translator too.  */
int
goonix_hurd_plain_node (int dirfd, const char *name)
{
  struct stat st;
  int fd, err;

  if (name[0] == '\0' || strchr (name, '/') != NULL)
    {
      errno = EINVAL;
      return -1;
    }
  /* O_NOTRANS stops at the node under a translator on NAME, and O_NOLINK at a
     symbolic link.  Not O_NOFOLLOW: with it the C library itself answers for
     links and translated nodes, and lets some of the latter through.  */
  do
    fd = openat (dirfd, name, O_NOTRANS | O_NOLINK | O_CLOEXEC);
  while (fd < 0 && errno == EINTR);
  if (fd < 0)
    return -1;
  if (fstat (fd, &st) < 0)
    err = errno;
  else
    err = st.st_mode & (S_IPTRANS | S_IATRANS) ? EPERM : 0;
  close (fd);
  if (err)
    {
      errno = err;
      return -1;
    }
  return 0;
}

/* Take the translator off the node FD, which was opened with O_NOTRANS and
   belongs to OWNER.  Its program is neither started nor asked.  A program that
   serves a node of our own user stays, for only the administrator can have
   set it, as for a file system mounted there: -1 with errno EBUSY.  */
int
goonix_hurd_drop_translator (int fd, uid_t owner)
{
  mach_port_t control = MACH_PORT_NULL;
  error_t err;
  file_t node = getdport (fd);

  if (node == MACH_PORT_NULL)
    return -1;
  if (owner == geteuid ())
    {
      mach_port_type_t type;

      err = file_get_translator_cntl (node, &control);
      if (err == ENXIO)
        err = 0;
      else if (! err && MACH_PORT_VALID (control))
        {
          /* The right to a program that has ended is a dead name.  */
          err = mach_port_type (mach_task_self (), control, &type);
          if (! err && ! (type & MACH_PORT_TYPE_DEAD_NAME))
            err = EBUSY;
          mach_port_deallocate (mach_task_self (), control);
        }
    }
  else
    err = 0;
  if (! err)
    err = file_set_translator (node, FS_TRANS_SET,
                               FS_TRANS_SET | FS_TRANS_ORPHAN, 0, "", 0,
                               MACH_PORT_NULL, MACH_MSG_TYPE_COPY_SEND);
  mach_port_deallocate (mach_task_self (), node);
  if (err)
    {
      errno = err;
      return -1;
    }
  return 0;
}
#else
/* Nothing to do on other systems.  */
typedef int goonix_hurd_unused;
#endif
