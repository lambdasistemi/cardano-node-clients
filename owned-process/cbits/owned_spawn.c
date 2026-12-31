/*
 * Fork a command that dies with its starter, running nothing of the caller's
 * runtime between the fork and the exec.
 *
 * The launcher of a threaded Haskell program cannot run Haskell in a forked
 * child without the runtime starting threads there. So the whole child is this
 * file: it makes only async-signal-safe calls and reads only what the calling
 * thread wrote before the fork.
 */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <paths.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef __APPLE__
#include <crt_externs.h>
#define OWNED_ENVIRONMENT (*_NSGetEnviron())
#define OWNED_DESCRIPTORS "/dev/fd"
#else
extern char **environ;
#define OWNED_ENVIRONMENT environ
#define OWNED_DESCRIPTORS "/proc/self/fd"
#endif

#ifdef __linux__
#include <sys/prctl.h>
#include <sys/syscall.h>
#ifndef CLOSE_RANGE_CLOEXEC
#define CLOSE_RANGE_CLOEXEC (1U << 2)
#endif
#endif

/* The step at which a child gave up; the launcher's words for each are in the
   Haskell module, by these numbers. */
enum owned_step {
  OWNED_SESSION = 1,
  OWNED_PARENT_DEATH = 2,
  OWNED_NO_PARENT_DEATH = 3,
  OWNED_LAUNCHER_GONE = 4,
  OWNED_UNSUPERVISED_GONE = 5,
  OWNED_START_CLOSED = 6,
  OWNED_START_UNEXPECTED = 7,
  OWNED_GROUP = 8,
  OWNED_STREAM = 9,
  OWNED_CLOSE_RANGE = 10,
  OWNED_GET_FLAGS = 11,
  OWNED_SET_FLAGS = 12,
  OWNED_MOVE = 13,
  OWNED_START_POLL = 14,
  OWNED_START_READ = 15,
  OWNED_SIGNAL = 16,
  OWNED_MASK = 17,
  OWNED_EXEC = 18
};

/* What a test asks of the child while it sets itself up. */
enum owned_in_child { OWNED_NOTHING = 0, OWNED_LEAD_GROUP = 1, OWNED_STOP = 2 };

struct owned_child {
  char *const *argv;       /* command and arguments, ending with NULL */
  char *const *candidates; /* the files to try in order, ending with NULL */
  char **shell_argv;       /* room for a script run by the shell */
  int log;
  int report_read;
  int report_write;
  int start_read;
  int start_write;
  int watch;        /* wait for the start byte, no parent-death signal */
  int death_signal; /* the parent-death signal, unless watching */
  pid_t launcher;
  int in_child;
  int bound; /* mark descriptors one by one below this, or 0: in one call */
  sigset_t mask;
};

/* The default search path the platform's execvp uses when PATH is unset,
   written to the caller's own buffer. */
void owned_default_path(char *path, size_t size) {
  const char *otherwise = "/bin:/usr/bin";
#ifdef __APPLE__
  otherwise = _PATH_DEFPATH;
#else
  size_t length = confstr(_CS_PATH, path, size);
  if (length != 0 && length <= size)
    return;
#endif
  strncpy(path, otherwise, size - 1);
  path[size - 1] = '\0';
}

/* Write what failed on the report pipe and end the child. */
static void give_up(const struct owned_child *child, int32_t step,
                    int32_t error) {
  int32_t record[2] = {step, error};
  const char *bytes = (const char *)record;
  size_t left = sizeof record;
  while (left > 0) {
    ssize_t written = write(child->report_write, bytes, left);
    if (written < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    bytes += written;
    left -= (size_t)written;
  }
  _exit(127);
}

/* Move a pipe end off 0, 1 or 2, where the log is about to be placed. */
static void above_standard(struct owned_child *child, int *descriptor) {
  int old = *descriptor;
  if (old > 2)
    return;
  int moved = fcntl(old, F_DUPFD_CLOEXEC, 3);
  if (moved < 0)
    give_up(child, OWNED_MOVE, errno);
  *descriptor = moved;
  close(old);
}

/* A handler of the launcher's must not run in the child; what the launcher
   ignores stays ignored. */
static void reset_caught_signals(const struct owned_child *child) {
  for (int signal = 1; signal < NSIG; signal++) {
    struct sigaction action;
    if (sigaction(signal, NULL, &action) != 0) {
      if (errno == EINVAL)
        continue; /* a number the system keeps for itself */
      give_up(child, OWNED_SIGNAL, errno);
    }
    if (action.sa_handler == SIG_IGN || action.sa_handler == SIG_DFL)
      continue;
    memset(&action, 0, sizeof action);
    action.sa_handler = SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(signal, &action, NULL) != 0)
      give_up(child, OWNED_SIGNAL, errno);
  }
}

/* Return once the launcher has sent the start byte; give up if it is gone. */
static void wait_for_start(const struct owned_child *child) {
  for (;;) {
    if (getppid() != child->launcher)
      give_up(child, OWNED_UNSUPERVISED_GONE, 0);
    struct pollfd start = {child->start_read, POLLIN, 0};
    int ready = poll(&start, 1, 100);
    if (ready < 0 && errno != EINTR)
      give_up(child, OWNED_START_POLL, errno);
    if (ready <= 0)
      continue;
    char byte = 0;
    ssize_t got = read(child->start_read, &byte, 1);
    if (got < 0 && errno == EINTR)
      continue;
    if (got < 0)
      give_up(child, OWNED_START_READ, errno);
    if (got != 1)
      give_up(child, OWNED_START_CLOSED, 0);
    if (byte != 'G')
      give_up(child, OWNED_START_UNEXPECTED, 0);
    return;
  }
}

static void log_on(const struct owned_child *child, int stream) {
  while (dup2(child->log, stream) < 0)
    if (errno != EINTR)
      give_up(child, OWNED_STREAM, errno);
  /* dup2 onto itself keeps a close-on-exec the log may have */
  if (fcntl(stream, F_SETFD, 0) < 0)
    give_up(child, OWNED_SET_FLAGS, errno);
}

/* Set close-on-exec on every descriptor above 2: the report pipe stays usable
   until the exec, and the command gets 0, 1 and 2 only. */
static void close_above_standard_at_exec(const struct owned_child *child) {
#if defined(__linux__) && defined(SYS_close_range)
  if (child->bound == 0) {
    if (syscall(SYS_close_range, 3U, ~0U, CLOSE_RANGE_CLOEXEC) != 0)
      give_up(child, OWNED_CLOSE_RANGE, errno);
    return;
  }
#endif
  for (int descriptor = 3; descriptor < child->bound; descriptor++) {
    int flags;
    do
      flags = fcntl(descriptor, F_GETFD);
    while (flags < 0 && errno == EINTR);
    if (flags < 0) {
      if (errno == EBADF)
        continue;
      give_up(child, OWNED_GET_FLAGS, errno);
    }
    int set;
    do
      set = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC);
    while (set < 0 && errno == EINTR);
    if (set < 0 && errno != EBADF)
      give_up(child, OWNED_SET_FLAGS, errno);
  }
}

/* Try the candidates as the platform's execvp tries the entries of PATH. */
static void execute(const struct owned_child *child) {
  int denied = 0;
  int last = ENOENT;
  for (char *const *candidate = child->candidates; *candidate; candidate++) {
    execve(*candidate, child->argv, OWNED_ENVIRONMENT);
    int error = errno;
#ifdef __APPLE__
    struct stat status;
    switch (error) {
    case E2BIG:
    case ENOMEM:
    case ETXTBSY:
      give_up(child, OWNED_EXEC, error);
      break;
    case ELOOP:
    case ENAMETOOLONG:
    case ENOENT:
    case ENOTDIR:
      last = error;
      break;
    case ENOEXEC:
      child->shell_argv[0] = child->argv[0];
      child->shell_argv[1] = *candidate;
      execve(_PATH_BSHELL, child->shell_argv, OWNED_ENVIRONMENT);
      give_up(child, OWNED_EXEC, errno);
      break;
    default:
      if (stat(*candidate, &status) != 0)
        last = errno;
      else if (error == EACCES)
        denied = 1;
      else
        give_up(child, OWNED_EXEC, error);
    }
#else
    if (error == ENOEXEC) {
      child->shell_argv[1] = *candidate;
      execve(_PATH_BSHELL, child->shell_argv, OWNED_ENVIRONMENT);
      error = errno;
    }
    switch (error) {
    case EACCES:
      denied = 1;
      /* fall through */
    case ENOENT:
    case ESTALE:
    case ENOTDIR:
    case ENODEV:
    case ETIMEDOUT:
      last = error;
      break;
    default:
      give_up(child, OWNED_EXEC, error);
    }
#endif
  }
#ifdef __APPLE__
  /* a search that found nothing reports an absence; a path reports its own */
  if (strchr(child->argv[0], '/') == NULL)
    last = ENOENT;
#endif
  give_up(child, OWNED_EXEC, denied ? EACCES : last);
}

/* The child, from the fork to the exec. It never returns. */
static void run_child(struct owned_child *child) {
  /* holding these open would keep the child waiting on itself */
  close(child->start_write);
  close(child->report_read);
  above_standard(child, &child->report_write);
  above_standard(child, &child->start_read);
  reset_caught_signals(child);
  if (sigprocmask(SIG_SETMASK, &child->mask, NULL) != 0)
    give_up(child, OWNED_MASK, errno);
  if (child->in_child == OWNED_LEAD_GROUP && setpgid(0, 0) != 0)
    give_up(child, OWNED_GROUP, errno);
  if (setsid() < 0)
    give_up(child, OWNED_SESSION, errno);
  if (child->in_child == OWNED_STOP)
    raise(SIGSTOP);
  if (!child->watch) {
#if defined(__linux__) && !defined(NODE_CLIENTS_NO_PRCTL)
    if (prctl(PR_SET_PDEATHSIG, (unsigned long)child->death_signal, 0UL, 0UL,
              0UL) != 0)
      give_up(child, OWNED_PARENT_DEATH, errno);
#else
    give_up(child, OWNED_NO_PARENT_DEATH, 0);
#endif
  }
  /* the launcher may have died before this: then nothing would signal us */
  if (getppid() != child->launcher)
    give_up(child, OWNED_LAUNCHER_GONE, 0);
  if (child->watch)
    wait_for_start(child);
  close(child->start_read);
  log_on(child, 1);
  log_on(child, 2);
  /* a launcher without standard input may have opened its log there */
  if (child->log == 0)
    close(0);
  close_above_standard_at_exec(child);
  execute(child);
}

/* Whether one call can set close-on-exec on a range: Linux 5.11 and later. */
static int marks_ranges(void) {
#if defined(__linux__) && defined(SYS_close_range)
  return syscall(SYS_close_range, ~0U, ~0U, CLOSE_RANGE_CLOEXEC) == 0;
#else
  return 0;
#endif
}

/* The number below which to mark descriptors one by one: the open-file limit,
   or more if a descriptor above it is held (the limit was lowered since), or
   -1 with errno set if either could not be read whole.

   The limit is walked up to 2^20 only: an unlimited one would take minutes.
   Another thread that raises the limit, or uses one above 2^20, and opens above
   this number between here and the fork would escape; nothing in this process
   is assumed to. */
static int descriptor_bound(void) {
  struct rlimit limit;
  if (getrlimit(RLIMIT_NOFILE, &limit) != 0)
    return -1;
  int bound = limit.rlim_cur > (rlim_t)(1 << 20) ? 1 << 20 : (int)limit.rlim_cur;
  DIR *held = opendir(OWNED_DESCRIPTORS);
  if (held == NULL)
    return -1;
  int error;
  for (;;) {
    /* NULL is the end of the list only if errno is still 0 */
    errno = 0;
    struct dirent *entry = readdir(held);
    if (entry == NULL) {
      error = errno;
      break;
    }
    int descriptor = atoi(entry->d_name);
    if (descriptor >= bound)
      bound = descriptor + 1;
  }
  closedir(held);
  if (error != 0) {
    errno = error;
    return -1;
  }
  return bound;
}

/*
 * Fork the child of one owned command. Returns its number, or -1 with errno set
 * and nothing started. A child that was forked is returned even when the
 * calling thread could not be given its signal mask back: mask_error then says
 * why. The pipes and the log stay the caller's.
 */
pid_t owned_spawn(char *const argv[], char *const candidates[], int log,
                  int report_read, int report_write, int start_read,
                  int start_write, int watch, int death_signal, pid_t launcher,
                  int in_child, int close_by_loop, int *mask_error) {
  struct owned_child child = {.argv = argv,
                              .candidates = candidates,
                              .log = log,
                              .report_read = report_read,
                              .report_write = report_write,
                              .start_read = start_read,
                              .start_write = start_write,
                              .watch = watch,
                              .death_signal = death_signal,
                              .launcher = launcher,
                              .in_child = in_child};
  *mask_error = 0;
  if (close_by_loop || !marks_ranges()) {
    child.bound = descriptor_bound();
    if (child.bound < 0)
      return -1;
  }
  size_t count = 0;
  while (argv[count] != NULL)
    count++;
  /* the shell, the script, the arguments after the command, and NULL */
  child.shell_argv = calloc(count + 2, sizeof *child.shell_argv);
  if (child.shell_argv == NULL)
    return -1;
  child.shell_argv[0] = (char *)_PATH_BSHELL;
  for (size_t index = 1; index < count; index++)
    child.shell_argv[index + 1] = argv[index];

  sigset_t all;
  sigfillset(&all);
  int error = pthread_sigmask(SIG_SETMASK, &all, &child.mask);
  if (error != 0) {
    free(child.shell_argv);
    errno = error;
    return -1;
  }
  pid_t pid = fork();
  if (pid == 0)
    run_child(&child);
  error = errno;
  *mask_error = pthread_sigmask(SIG_SETMASK, &child.mask, NULL);
  free(child.shell_argv);
  errno = error;
  return pid;
}
