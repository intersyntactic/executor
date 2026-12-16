// command_parent: the parent of a command is_executor runs.
//
//   command_parent <socket> <root> <folder> <file> [args...]
//                                 run <file> for the host, with
//                                 <file> [args...] as its argv, refusing
//                                 it unless the folder it starts in is at
//                                 exactly <folder>, the path the consent
//                                 gate was shown (both <root> and <folder>
//                                 are paths with no symlinks). <file> is
//                                 what --find answered and the gate was
//                                 shown: nothing is searched for here, and
//                                 the program is told that file as its name,
//                                 so what runs is exactly what was shown.
//   command_parent --find <name>  print `found <file>` and exit 0, where
//                                 <file> is the absolute path of what
//                                 <name> names: itself when it has a `/`
//                                 (read from this process's folder), else
//                                 the first file in PATH's absolute entries
//                                 this process may execute. Else print
//                                 `error <errno> <text>` (ENOENT, or EACCES
//                                 when a file of that name is there but may
//                                 not be run; <text> is strerror's) and
//                                 exit 1
//   command_parent --probe        exit 0, printing `subreaper <0|1>`, and on
//                                 Linux ` deathsignal <0|1>` after it
//
// The command parent holds the command unreaped after it exits, so the
// command's pid and process group cannot be reused, and it is the only process
// that signals them. The host (is_executor, in Dart) never signals anything;
// it asks over a unix socket.
//
// Protocol: one line per message, tagged; no order is promised between tags
// except that started comes first, and running or execfailed comes before
// any exited or signalled line.
//   command parent -> host:
//     started <pid> subreaper <0|1>
//     running | execfailed <errno> <text> | outside | moved | no-folder | unplaced
//       | no-interpreter | no-death-signal
//                 (the exec, either way. <text>: strerror's for <errno>. outside: the folder is not in <root>;
//                 moved: it is in <root>, but not at <folder>;
//                 no-folder: it is gone; unplaced: a folder on <folder>, or
//                 above the one held, could not be passed; no-interpreter: the program is there, the interpreter
//                 it names is not; no-death-signal: on Linux, the command
//                 could not be set to die with the command parent, so it was
//                 not run)
//     exited <code> | signalled <signal>
//     none-seen | incomplete <n> | unknown         (answers kill)
//     leftovers group <n> adopted <n|-1> | leftovers unknown
//   host -> command parent:
//     kill        kill the command's process group; answered
//     leftovers   what is still running; answered
//     release     reap the command and exit with its code
//     abandon     the host has stopped waiting: keep killing the group until
//                 none is seen, then reap and exit
// EOF from the host before release or abandon, or a line that cannot be
// sent, means the host is gone: kill everything (on Linux, also orphans
// re-parented here as subreaper) until none is seen, then reap and exit.
//
// Everything a census reports is what could be seen: a scan of processes
// observes, it does not prove (another user's process can be hidden).
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#include <sys/syscall.h>
#else
#include <libproc.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#endif

// Signals a terminal or a supervisor sends to the host's whole group or
// session. The command parent ignores them, so host death reaches it only as
// socket EOF; the command gets the defaults back before exec.
static const int kHostSignals[] = {SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU};
#define N_HOST_SIGNALS (sizeof kHostSignals / sizeof kHostSignals[0])

// Sent on the exec-error pipe in place of an errno, which is never negative.
// kOutside: the folder the command is in is not inside the root, or the
// root's path no longer leads to a folder. kNoFolder: that folder has been
// removed since the start. kNoInterpreter: the program's file is there, but
// the interpreter it names (its #! line, or a binary's loader) is not.
// kUnplaced: where the folder is could not be checked (a folder on the
// approved path, or above the one held, could not be passed).
// kMoved: the folder is inside the root, but not at the path that was shown.
// kNoDeathSignal (Linux): the command could not be set to die with the
// command parent (the system refused PR_SET_PDEATHSIG), so it was not run.
static const int kOutside = -1, kNoFolder = -2, kNoInterpreter = -3, kUnplaced = -4,
                 kMoved = -5, kNoDeathSignal = -6;

// Opens a folder to pass through, not to read: one that may be searched but
// not listed opens too.
#ifdef __linux__
#define kWalkFlags (O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#else
#define kWalkFlags (O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
#endif

static int same_file(const struct stat *a, const struct stat *b) {
  return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

// Whether a walk's errno says the path no longer leads to a folder free of
// links (nothing there, a file, or a link), rather than that a step could not
// be taken.
static int leads_nowhere(int err) { return err == ENOENT || err == ENOTDIR || err == ELOOP; }

// Walks path, absolute, from / one name at a time, refusing a symlink at any
// step, and fills end with what is at the end of it. When along is given,
// *seen is set if along is passed on the way (the end included). Returns 0,
// or errno: ELOOP or ENOTDIR for a link or a file where a folder was.
// Nothing about the folder's name is compared, so a volume that folds case
// or Unicode form finds it by any spelling it answers to.
static int walk(const char *path, struct stat *end, const struct stat *along, int *seen) {
  if (path[0] != '/') return EINVAL;
  int fd = open("/", kWalkFlags);
  if (fd < 0) return errno;
  for (const char *p = path;;) {
    if (fstat(fd, end) != 0) { int e = errno; close(fd); return e; }
    if (along && same_file(end, along)) *seen = 1;
    while (*p == '/') p++;
    if (!*p) { close(fd); return 0; }
    const char *slash = strchr(p, '/');
    size_t n = slash ? (size_t)(slash - p) : strlen(p);
    char name[NAME_MAX + 1];
    if (n > NAME_MAX) { close(fd); return ENAMETOOLONG; }
    memcpy(name, p, n); name[n] = 0;
    // A resolved path has neither; one that did could leave the walk.
    if (!strcmp(name, ".") || !strcmp(name, "..")) { close(fd); return EINVAL; }
    int next = openat(fd, name, kWalkFlags);
    int e = errno;
    close(fd);
    if (next < 0) return e;
    fd = next;
    p += n;
  }
}

// Whether the folder this process holds is root or below it, by climbing
// `..` from it: 1 or 0, or -1 when a step could not be taken.
static int held_inside(const struct stat *root) {
  int fd = open(".", kWalkFlags);
  if (fd < 0) return -1;
  for (int depth = 0; depth < PATH_MAX / 2; depth++) {
    struct stat here, up;
    if (fstat(fd, &here) != 0) break;
    if (same_file(&here, root)) { close(fd); return 1; }
    int parent = openat(fd, "..", kWalkFlags);
    if (parent < 0 || fstat(parent, &up) != 0) { if (parent >= 0) close(parent); break; }
    close(fd);
    fd = parent;
    if (same_file(&here, &up)) { close(fd); return 0; }  // / is its own parent
  }
  close(fd);
  return -1;
}

enum {
  kRoundMs = 10,          // between kill rounds while the host waits
  kKillBudgetMs = 1000,   // how long the host's kill waits for an answer
  kCustodyMaxMs = 1000,   // the longest pause between rounds in custody
  kBlindGiveUpMs = 60000, // custody with no census at all ends after this
  kEmptyToSee = 2,        // consecutive empty censuses that make none-seen
};

static int wake[2];
static void on_chld(int sig) { (void)sig; int e = errno; (void)!write(wake[1], "c", 1); errno = e; }

static void set_flags(int fd, int nonblock) {
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  if (nonblock) fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
}

// Monotonic: a wall clock set back would stall every deadline and pause.
static long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

// Whether this process may signal one running as real uid r, saved uid sv:
// root may; otherwise its real or effective uid must be the target's real or
// saved one. A process that changed user (a setuid program) can be seen but
// not killed, and is counted apart so it cannot hold custody open for ever.
static int may_signal(uid_t r, uid_t sv) {
  uid_t me = getuid(), eme = geteuid();
  return eme == 0 || me == r || me == sv || eme == r || eme == sv;
}

// Set when a line could not be sent: the socket failed, or the host has not
// read for a second. Either way it is gone, and everything is killed, so a
// full buffer alone (a host busy for a moment) must not set it.
static int host_gone = 0;
static int s = -1;  // the socket; -1 once the command parent stops listening
static void send_line(const char *line, int n) {
  if (n <= 0 || s < 0 || host_gone) return;
  size_t sent = 0;
  while (sent < (size_t)n) {
    ssize_t w = send(s, line + sent, (size_t)n - sent, MSG_DONTWAIT);
    if (w > 0) { sent += (size_t)w; continue; }
    if (w < 0 && errno == EINTR) continue;
    if (w < 0 && errno == EAGAIN) {
      struct pollfd out = {s, POLLOUT, 0};
      if (poll(&out, 1, 1000) > 0 && (out.revents & POLLOUT)) continue;
    }
    host_gone = 1;
    return;
  }
}

static void say(const char *fmt, long a, long b) {
  char line[96];
  int n = snprintf(line, sizeof line, fmt, a, b);
  if (n < (int)sizeof line) send_line(line, n);
}

// `<tag> <e> <strerror's text for e>`, cut short to fit, with its newline.
static int errno_line(char *line, size_t size, const char *tag, int e) {
  int n = snprintf(line, size, "%s %d %s", tag, e, strerror(e));
  if (n < 0) return n;
  if ((size_t)n > size - 2) n = (int)size - 2;
  line[n++] = '\n';
  line[n] = 0;
  return n;
}

// Whether the command itself is still running: 1 yes, 0 exited, -1 cannot tell.
static int c_live(pid_t c) {
  for (;;) {
    siginfo_t si;
    memset(&si, 0, sizeof si);
    if (waitid(P_PID, (id_t)c, &si, WEXITED | WNOHANG | WNOWAIT) == 0) return si.si_pid != c;
    if (errno != EINTR) return -1;
  }
}

// One look at what is running: live members of the command's group (the
// command included, even before it has made the group) and live adopted
// orphans outside the group, each that this process may signal; and those it
// may not (unkillable). failed: the look could not be taken whole.
struct Census { int self, group, adopted, unkillable, adopted_unkillable, failed; };

#ifdef __linux__
// /proc/<p>/stat: state, ppid, pgrp. 1 read, 0 gone, -1 could not look.
static int proc_stat(pid_t p, char *state, int *ppid, int *pgrp) {
  char path[64], buf[512];
  snprintf(path, sizeof path, "/proc/%d/stat", (int)p);
  int fd = open(path, O_RDONLY);
  if (fd < 0) return (errno == ENOENT || errno == ESRCH) ? 0 : -1;
  ssize_t r = read(fd, buf, sizeof buf - 1);
  int e = errno;
  close(fd);
  if (r < 0) return e == ESRCH ? 0 : -1;
  if (r == 0) return 0;
  buf[r] = 0;
  char *rp = strrchr(buf, ')');  // the command name may hold spaces and parens
  return (rp && sscanf(rp + 2, "%c %d %d", state, ppid, pgrp) == 3) ? 1 : -1;
}

// The command parent's own children but c, read to EOF from its children
// list; a pid is parsed only when whitespace ends it, so none is ever cut
// short.
// Every pid in it is the command parent's unreaped child, so its id is ours.
// Returns how many were written to *out (malloc'd), or -1.
static int adopted_pids(pid_t c, pid_t **out) {
  char path[64];
  snprintf(path, sizeof path, "/proc/self/task/%d/children", (int)getpid());
  int fd = open(path, O_RDONLY);
  if (fd < 0) return -1;
  size_t cap = 4096, len = 0;
  char *buf = malloc(cap);
  for (;;) {
    if (!buf) { close(fd); return -1; }
    if (len == cap) {
      char *nb = realloc(buf, cap * 2);
      if (!nb) { free(buf); close(fd); return -1; }
      buf = nb; cap *= 2;
    }
    ssize_t r = read(fd, buf + len, cap - len);
    if (r < 0) { if (errno == EINTR) continue; free(buf); close(fd); return -1; }
    if (r == 0) break;
    len += (size_t)r;
  }
  close(fd);
  pid_t *pids = malloc((len / 2 + 1) * sizeof *pids);
  if (!pids) { free(buf); return -1; }
  int n = 0;
  size_t i = 0;
  while (i < len) {
    while (i < len && (buf[i] == ' ' || buf[i] == '\n')) i++;
    size_t start = i;
    while (i < len && buf[i] >= '0' && buf[i] <= '9') i++;
    if (i == start) { if (i < len) i++; continue; }
    if (i == len) break;  // no terminator: not a whole pid
    pid_t p = (pid_t)strtol(buf + start, NULL, 10);
    if (p > 0 && p != c) pids[n++] = p;
  }
  free(buf);
  *out = pids;
  return n;
}

// Reaps the adopted orphans that have exited (never c).
static void reap_adopted(pid_t c) {
  pid_t *pids;
  int n = adopted_pids(c, &pids);
  for (int i = 0; i < n; i++) {
    char st; int ppid, pgrp;
    int r = proc_stat(pids[i], &st, &ppid, &pgrp);
    if (r == 0 || (r > 0 && st == 'Z')) waitpid(pids[i], NULL, WNOHANG);
  }
  if (n >= 0) free(pids);
}

// /proc/<p>/status: real and saved uid. 1 read, 0 gone, -1 could not look.
static int proc_uids(pid_t p, uid_t *r, uid_t *sv) {
  char path[64], buf[2048];
  snprintf(path, sizeof path, "/proc/%d/status", (int)p);
  int fd = open(path, O_RDONLY);
  if (fd < 0) return (errno == ENOENT || errno == ESRCH) ? 0 : -1;
  ssize_t n = read(fd, buf, sizeof buf - 1);
  int e = errno;
  close(fd);
  if (n < 0) return e == ESRCH ? 0 : -1;
  if (n == 0) return 0;
  buf[n] = 0;
  char *u = strstr(buf, "\nUid:");
  unsigned long rr, ee, ss;
  if (!u || sscanf(u + 5, "%lu %lu %lu", &rr, &ee, &ss) != 3) return -1;
  *r = (uid_t)rr;
  *sv = (uid_t)ss;
  return 1;
}

// Adds live process p to k as one this process may signal, or may not.
// 0 counted or gone, -1 the look failed.
static int count(pid_t p, int *mayKill, int *mayNot) {
  uid_t r, sv;
  int got = proc_uids(p, &r, &sv);
  if (got < 0) return -1;
  if (got == 0) return 0;
  if (may_signal(r, sv)) (*mayKill)++; else (*mayNot)++;
  return 0;
}

static struct Census census(pid_t c, int kill_adopted) {
  struct Census k = {0, 0, 0, 0, 0, 0};
  int self = c_live(c);
  if (self < 0) { k.failed = 1; return k; }
  // self is what count found, not what c_live saw: c can die between them.
  if (self && count(c, &k.group, &k.unkillable) < 0) { k.failed = 1; return k; }
  k.self = k.group + k.unkillable;
  DIR *d = opendir("/proc");
  if (!d) { k.failed = 1; return k; }
  struct dirent *e;
  while ((e = readdir(d))) {
    pid_t p = (pid_t)atoi(e->d_name);
    if (p <= 0 || p == c) continue;
    char st; int ppid, pgrp;
    int r = proc_stat(p, &st, &ppid, &pgrp);
    if (r < 0) { k.failed = 1; break; }
    if (r > 0 && pgrp == c && st != 'Z' && count(p, &k.group, &k.unkillable) < 0) { k.failed = 1; break; }
  }
  closedir(d);
  if (k.failed) return k;
  pid_t *pids;
  int n = adopted_pids(c, &pids);
  if (n < 0) { k.failed = 1; return k; }
  for (int i = 0; i < n; i++) {
    char st; int ppid, pgrp;
    int r = proc_stat(pids[i], &st, &ppid, &pgrp);
    if (r < 0) { k.failed = 1; break; }
    if (r == 0 || st == 'Z') { waitpid(pids[i], NULL, WNOHANG); continue; }
    if (pgrp == c) continue;  // counted in the group already
    int before = k.adopted;
    if (count(pids[i], &k.adopted, &k.adopted_unkillable) < 0) { k.failed = 1; break; }
    if (kill_adopted && k.adopted > before) kill(pids[i], SIGKILL);
  }
  free(pids);
  return k;
}

static int set_subreaper(void) { return prctl(PR_SET_CHILD_SUBREAPER, 1) == 0; }

static void close_from(int lowest) {
#ifdef SYS_close_range
  if (syscall(SYS_close_range, (unsigned)lowest, ~0U, 0) == 0) return;
#endif
  long top = sysconf(_SC_OPEN_MAX);
  if (top < 0 || top > 65536) top = 65536;
  for (int fd = lowest; fd < top; fd++) close(fd);
}
#else
static void reap_adopted(pid_t c) { (void)c; }

// macOS: kill(-g, 0) answers EPERM both for a group holding only its zombie
// leader and for a live member that is someone else's, so it cannot count.
// libproc lists the group; the short info call succeeds for any live process
// (another user's included) and fails with ESRCH for a zombie or one gone.
// There is no subreaper: adopted is always 0 here, and leftovers says -1.
// Adds p to k if it is live: as one this process may signal, or may not.
// 0 counted or gone (a zombie included), -1 the look failed.
static int count(pid_t p, int *mayKill, int *mayNot) {
  struct proc_bsdshortinfo si;
  errno = 0;
  if (proc_pidinfo(p, PROC_PIDT_SHORTBSDINFO, 0, &si, sizeof si) != (int)sizeof si) {
    return errno == ESRCH ? 0 : -1;
  }
  if (si.pbsi_status == SZOMB) return 0;
  if (may_signal(si.pbsi_ruid, si.pbsi_svuid)) (*mayKill)++; else (*mayNot)++;
  return 0;
}

static struct Census census(pid_t c, int kill_adopted) {
  (void)kill_adopted;
  struct Census k = {0, 0, 0, 0, 0, 0};
  int self = c_live(c);
  if (self < 0) { k.failed = 1; return k; }
  // self is what count found, not what c_live saw: c can die between them.
  if (self && count(c, &k.group, &k.unkillable) < 0) { k.failed = 1; return k; }
  k.self = k.group + k.unkillable;
  int cap = 256, n = 0;
  pid_t *pids = NULL;
  for (;;) {
    pid_t *np = realloc(pids, (size_t)cap * sizeof *pids);
    if (!np) { free(pids); k.failed = 1; return k; }
    pids = np;
    // Returns 0, not -1, when the call fails, so 0 alone does not mean
    // empty: the failed call leaves errno set. An empty answer is real
    // before the command has made its group (or if it died before it could).
    errno = 0;
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)c, pids, cap * (int)sizeof *pids);
    if (bytes < 0 || (bytes == 0 && errno != 0)) { free(pids); k.failed = 1; return k; }
    n = bytes / (int)sizeof *pids;
    if (n < cap) break;  // room to spare: the list is whole
    cap *= 2;
  }
  for (int i = 0; i < n; i++) {
    if (pids[i] <= 0 || pids[i] == c) continue;
    if (count(pids[i], &k.group, &k.unkillable) < 0) { k.failed = 1; break; }
  }
  free(pids);
  return k;
}

static int set_subreaper(void) { return 0; }

static void close_from(int lowest) {
  // /dev/fd lists what is open; collect first, since closing changes it.
  int fds[1024], n = 0;
  DIR *d = opendir("/dev/fd");
  if (d) {
    struct dirent *e;
    while ((e = readdir(d)) && n < 1024) {
      int fd = atoi(e->d_name);
      if (fd >= lowest && fd != dirfd(d)) fds[n++] = fd;
    }
    closedir(d);
    for (int i = 0; i < n; i++) close(fds[i]);
    if (n < 1024) return;
  }
  long top = sysconf(_SC_OPEN_MAX);
  if (top < 0 || top > 65536) top = 65536;
  for (int fd = lowest; fd < top; fd++) close(fd);
}
#endif

// Killing, advanced one round per poll tick so the socket is still read while
// it runs. While the host waits (answer set) it is bounded by kKillBudgetMs;
// in custody (after abandon, or with the host gone) it goes on, pausing
// longer each round, until none is seen.
struct Killing {
  int active, subtree, answer, custody;
  long deadline, next, pause, blind_since;
  int empties;
};

static int kill_tick(pid_t c, struct Killing *k) {
  kill(c, SIGKILL);   // the command parent's unreaped child; before setsid there is no group yet
  kill(-c, SIGKILL);  // POSIX: no other group can have c's id while c exists
  struct Census seen = census(c, k->subtree);
  // What signalling can still end, and what it cannot (another user's): only
  // the first keeps killing going; both keep the answer from none-seen.
  int left = seen.group + (k->subtree ? seen.adopted : 0);
  int stuck = seen.unkillable + (k->subtree ? seen.adopted_unkillable : 0);
  long now = now_ms();
  if (seen.failed) {
    k->empties = 0;
    if (!k->blind_since) k->blind_since = now;
  } else {
    k->blind_since = 0;
    k->empties = left == 0 ? k->empties + 1 : 0;
  }
  if (k->answer) {
    if (seen.failed) { say("unknown\n", 0, 0); k->answer = 0; }
    else if (k->empties >= kEmptyToSee && stuck) { say("incomplete %ld\n", stuck, 0); k->answer = 0; }
    else if (k->empties >= kEmptyToSee) { say("none-seen\n", 0, 0); k->answer = 0; }
    else if (now >= k->deadline) { say("incomplete %ld\n", left + stuck, 0); k->answer = 0; }
    if (!k->answer && !k->custody) { k->active = 0; return 1; }
  }
  if (k->custody) {
    if (k->empties >= kEmptyToSee) { k->active = 0; return 1; }
    if (k->blind_since && now - k->blind_since >= kBlindGiveUpMs) { k->active = 0; return 1; }
    k->pause = k->pause * 2 > kCustodyMaxMs ? kCustodyMaxMs : k->pause * 2;
  }
  k->next = now + (k->custody ? k->pause : kRoundMs);
  return 0;
}

extern char **environ;

// Where the folder this process holds is now: 0 when it is at exactly
// folder, the path the consent gate was shown, else the sentinel saying why
// not. The folder is the one at the end of folder walked with no symlink,
// with root passed on the way: the same file, not the same spelling, since
// getcwd on a volume that folds case answers with whichever spelling was
// looked up first. When it is not, getcwd failing with ENOENT says it has
// been removed (a removed folder's link count is not 0 on every filesystem:
// APFS keeps 2), else climbing from it says whether it is still in root.
static int misplaced(const char *root, const char *folder) {
  struct stat held, top, end;
  if (stat(".", &held) != 0) return errno == ENOENT ? kNoFolder : kUnplaced;
  int in_root = 0;
  int root_err = walk(root, &top, NULL, NULL);
  int folder_err = root_err ? 0 : walk(folder, &end, &top, &in_root);
  if (!root_err && !folder_err && in_root && same_file(&end, &held)) return 0;
  char here[PATH_MAX];
  if (!getcwd(here, sizeof here) && errno == ENOENT) return kNoFolder;
  // The root's path leads to no folder free of links: nothing is inside it.
  if (root_err) return leads_nowhere(root_err) ? kOutside : kUnplaced;
  // A step that could not be taken says nothing about where the folder is.
  if (folder_err && !leads_nowhere(folder_err)) return kUnplaced;
  switch (held_inside(&top)) {
    case 1: return kMoved;
    case 0: return kOutside;
    default: return kUnplaced;
  }
}

// Finds name on PATH as bash does, but in absolute entries only: the first
// holding a regular file this process may execute, written into full.
// Returns 0 when found; else EACCES when a regular file of that name was
// there but may not be run (as bash reports it), else ENOENT. Nothing is
// executed, so no errno from a failed exec has to be read as "try the next
// one" or "stop".
static int find_on_path(const char *name, char *full, size_t size) {
  const char *path = getenv("PATH");
  if (!path) path = "/usr/bin:/bin";
  size_t nlen = strlen(name);
  int denied = 0;
  for (const char *p = path;; ) {
    const char *end = strchr(p, ':');
    size_t dlen = end ? (size_t)(end - p) : strlen(p);
    // An empty or relative entry would search the folder the command runs
    // in, where a file planted under an approved name would run in place of
    // the program meant: it is passed over. An entry too long to make a path
    // from cannot hold the file.
    if (dlen > 0 && p[0] == '/' && dlen + 1 + nlen + 1 <= size) {
      memcpy(full, p, dlen); full[dlen] = '/'; memcpy(full + dlen + 1, name, nlen + 1);
      struct stat st;
      if (stat(full, &st) == 0 && S_ISREG(st.st_mode)) {
        if (access(full, X_OK) == 0) return 0;
        // Only EACCES is "there, but may not be run": a file gone since the
        // stat, or one that could not be read, is passed over as bash does.
        if (errno == EACCES) denied = 1;
      }
    }
    if (!end) return denied ? EACCES : ENOENT;
    p = end + 1;
  }
}

// The absolute path full, in place, with each `.` segment and repeated `/`
// taken out: the same file, named as a person reads it. `..` is kept, since
// the kernel resolves it through the real folder, which may be a link. A
// trailing `/` is kept too: it makes a file's name fail, as it should.
static void fold_dots(char *full) {
  char *w = full + 1;
  const char *r = full + 1;
  int trailing = 1;
  for (;;) {
    const char *end = strchr(r, '/');
    size_t len = end ? (size_t)(end - r) : strlen(r);
    int skip = len == 0 || (len == 1 && r[0] == '.');
    if (!skip) { memmove(w, r, len); w += len; *w++ = '/'; }
    if (!end) { trailing = skip; break; }
    r = end + 1;
  }
  if (!trailing && w > full + 1) w--;
  *w = '\0';
}

// The absolute file name names, written into full: itself when it has a `/`
// (read from this process's folder when relative), when it is a regular
// file this process may execute; else find_on_path's answer. Returns 0, or
// stat's errno when it cannot be looked at (ENOENT when nothing is there),
// EACCES when something is but may not be run. The name written is folded
// by fold_dots.
static int find_file(const char *name, char *full, size_t size) {
  if (!strchr(name, '/')) {
    int why = find_on_path(name, full, size);
    if (!why) fold_dots(full);
    return why;
  }
  if (name[0] == '/') {
    if (strlen(name) + 1 > size) return ENAMETOOLONG;
    strcpy(full, name);
  } else {
    char here[PATH_MAX];
    if (!getcwd(here, sizeof here)) return errno;
    if ((size_t)snprintf(full, size, "%s/%s", here, name) >= size) return ENAMETOOLONG;
  }
  fold_dots(full);
  // The same test as a PATH entry's: a regular file this process may
  // execute. Anything else that is there (a folder, a device) may not be
  // run, as execve would say.
  struct stat st;
  if (stat(full, &st) != 0) return errno;
  if (!S_ISREG(st.st_mode)) return EACCES;
  return access(full, X_OK) == 0 ? 0 : EACCES;
}

// execve of args[0], with args as its argv, with no shell behind it: execvp
// runs a file with no #! line through /bin/sh (ENOEXEC), and argv here is
// argv, never a shell. args[0] is the file --find answered before the gate,
// so nothing is searched for, and the program's name is that file: what
// runs is exactly what the gate was shown, or nothing. There is one execve,
// so any failure is that file's. It is made only while the folder is at
// exactly folder.
// Returns only on failure: a sentinel from misplaced; kNoInterpreter when the
// file is still there but execve said ENOENT or ENOTDIR, so what is missing
// is the interpreter it names, or a folder on that interpreter's path (bash's
// "bad interpreter"); else execve's errno.
static int exec_file(char **args, const char *root, const char *folder) {
  const char *file = args[0];
  int why;
  if ((why = misplaced(root, folder))) return why;
  execve(file, args, environ);
  // access() sets errno too: what decides is what execve said.
  int err = errno;
  if ((err == ENOENT || err == ENOTDIR) && access(file, F_OK) == 0) return kNoInterpreter;
  return err;
}

static void start_custody(struct Killing *k, int subtree) {
  long now = now_ms();
  if (!k->active) { *k = (struct Killing){0}; k->next = now; }
  k->active = 1;
  k->custody = 1;
  k->subtree |= subtree;
  k->pause = kRoundMs;
  k->empties = 0;
}

int main(int argc, char **argv) {
  // Runs, and says what it can do here: whether orphans can be adopted (a
  // seccomp profile can deny it), so the host can say what it promises.
  if (argc == 2 && !strcmp(argv[1], "--probe")) {
#ifdef __linux__
    // The child sets the same death signal before every exec, under the same
    // restrictions as this process: refused here, it would be refused there.
    printf("subreaper %d deathsignal %d\n", set_subreaper(),
           prctl(PR_SET_PDEATHSIG, SIGKILL) == 0);
#else
    printf("subreaper %d\n", set_subreaper());
#endif
    return 0;
  }
  if (argc == 3 && !strcmp(argv[1], "--find")) {
    char full[PATH_MAX];
    int why = find_file(argv[2], full, sizeof full);
    if (why) {
      char line[160];
      if (errno_line(line, sizeof line, "error", why) > 0) fputs(line, stdout);
      return 1;
    }
    printf("found %s\n", full);
    return 0;
  }
  // <file> absolute: execve reads a relative one from the folder, which
  // would be a search after all.
  if (argc < 5 || argv[4][0] != '/') { fprintf(stderr, "usage: command_parent <socket> <root> <folder> <file> [args...] | --find <name> | --probe (<file> absolute)\n"); return 125; }
  close_from(3);  // whatever the host left open beyond stdio is not ours to hold
  s = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un a;
  memset(&a, 0, sizeof a);
  a.sun_family = AF_UNIX;
  if (s < 0 || strlen(argv[1]) >= sizeof a.sun_path) { fprintf(stderr, "command_parent: bad socket path\n"); return 125; }
  strcpy(a.sun_path, argv[1]);
  if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) { perror("command_parent: connect"); return 125; }
  set_flags(s, 1);

  // Out of the host's group and session: a terminal's Ctrl-C or hangup, or a
  // signal to the host's group, does not reach the command parent.
  setsid();
  struct sigaction ign;
  memset(&ign, 0, sizeof ign);
  ign.sa_handler = SIG_IGN;
  for (size_t i = 0; i < N_HOST_SIGNALS; i++) sigaction(kHostSignals[i], &ign, NULL);
  sigaction(SIGPIPE, &ign, NULL);
  int subreaper = set_subreaper();
  int ep[2];
  if (pipe(wake) != 0 || pipe(ep) != 0) return 125;
  set_flags(wake[0], 1); set_flags(wake[1], 1);
  set_flags(ep[0], 1); set_flags(ep[1], 0);
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_chld;
  sa.sa_flags = SA_RESTART | SA_NOCLDSTOP;
  sigaction(SIGCHLD, &sa, NULL);

  pid_t me = getpid();
  pid_t c = fork();
  if (c < 0) return 125;
  if (c == 0) {
    // The command parent's ends are not the command's: holding the socket would
    // hide the host's EOF from the command parent for as long as exec takes.
    close(s); close(wake[0]); close(wake[1]); close(ep[0]);
#ifdef __linux__
    // The command parent killed from outside takes the command with it
    // (unless the command changes credentials, which clears this). Where the
    // system refuses it, the command does not run without that promise.
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) { int e = kNoDeathSignal; (void)!write(ep[1], &e, sizeof e); _exit(126); }
    if (getppid() != me) _exit(125);
#endif
    // Ignored dispositions survive exec: give the command the defaults.
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    for (size_t i = 0; i < N_HOST_SIGNALS; i++) sigaction(kHostSignals[i], &dfl, NULL);
    sigaction(SIGPIPE, &dfl, NULL);
    sigaction(SIGCHLD, &dfl, NULL);
    if (setsid() < 0) { int e = errno; (void)!write(ep[1], &e, sizeof e); _exit(126); }
    // Run only in the folder at exactly the path the consent gate was shown
    // (exec_file checks just before the exec). A folder moved while the
    // command runs is beyond any check made at its start; this one closes the
    // gap between the gate and the exec, up to the few instructions from the
    // check to execve.
    int e = exec_file(argv + 4, argv[2], argv[3]);
    (void)!write(ep[1], &e, sizeof e);
    _exit(e == ENOENT ? 127 : 126);
  }
  (void)me;
  close(ep[1]);
  // The command has the stdio and the folder now. Holding copies of the
  // pipes would keep them open after the command and what it left are gone;
  // holding the folder would keep it from being removed.
  int nul = open("/dev/null", O_RDWR);
  dup2(nul, 0); dup2(nul, 1); dup2(nul, 2);
  if (nul > 2) close(nul);
  if (chdir("/") != 0) {}
  say("started %ld subreaper %ld\n", (long)c, subreaper);

  int reported = 0, released = 0, ep_open = 1;
  char line[64];
  size_t len = 0;
  struct Killing k = {0};
  for (;;) {
    if (host_gone && s >= 0) {
      // The host is gone: everything, until none is seen.
      close(s); s = -1;
      start_custody(&k, 1);
    }
    long timeout = -1;
    if (k.active) { timeout = k.next - now_ms(); if (timeout < 0) timeout = 0; }
    struct pollfd p[3] = {{s, POLLIN, 0}, {wake[0], POLLIN, 0}, {ep_open ? ep[0] : -1, POLLIN, 0}};
    int r = poll(p, 3, (int)timeout);
    if (r < 0 && errno != EINTR) break;
    if (r > 0 && ep_open && p[2].revents) {
      int e;
      ssize_t got = read(ep[0], &e, sizeof e);
      if (got == (ssize_t)sizeof e && e == kOutside) say("outside\n", 0, 0);
      else if (got == (ssize_t)sizeof e && e == kMoved) say("moved\n", 0, 0);
      else if (got == (ssize_t)sizeof e && e == kNoFolder) say("no-folder\n", 0, 0);
      else if (got == (ssize_t)sizeof e && e == kNoInterpreter) say("no-interpreter\n", 0, 0);
      else if (got == (ssize_t)sizeof e && e == kUnplaced) say("unplaced\n", 0, 0);
      else if (got == (ssize_t)sizeof e && e == kNoDeathSignal) say("no-death-signal\n", 0, 0);
      else if (got == (ssize_t)sizeof e) {
        char line[160];
        send_line(line, errno_line(line, sizeof line, "execfailed", e));
      }
      else if (got == 0) say("running\n", 0, 0);  // EOF: the exec closed it
      if (got >= 0 || errno != EAGAIN) { close(ep[0]); ep_open = 0; }
    }
    if (r > 0 && p[1].revents) {
      char b[64];
      while (read(wake[0], b, sizeof b) > 0) {}
      reap_adopted(c);
    }
    // Asked on every pass, not only on a wake: a cheap call, and no wake can
    // be missed. Only once the exec-error pipe is done, which the command
    // writes before it exits, so execfailed comes before its exited line.
    if (!reported && !ep_open) {
      siginfo_t si;
      memset(&si, 0, sizeof si);
      // WNOWAIT: read the status, leave the zombie, keep the ids pinned.
      if (waitid(P_PID, (id_t)c, &si, WEXITED | WNOHANG | WNOWAIT) == 0 && si.si_pid == c) {
        say(si.si_code == CLD_EXITED ? "exited %ld\n" : "signalled %ld\n", si.si_status, 0);
        reported = 1;
      }
    }
    if (r > 0 && s >= 0 && p[0].revents) {
      char b[64];
      ssize_t n = read(s, b, sizeof b);
      if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) { host_gone = 1; continue; }
      for (ssize_t i = 0; i < n; i++) {
        if (b[i] != '\n') { if (len < sizeof line - 1) line[len++] = b[i]; continue; }
        line[len] = 0;
        len = 0;
        if (!strcmp(line, "kill")) {
          // Asked: the group, as the host's kill always has. One already
          // running answers once.
          if (!k.active) { k = (struct Killing){0}; k.active = 1; k.next = now_ms(); }
          if (!k.custody) { k.answer = 1; k.deadline = now_ms() + kKillBudgetMs; }
        } else if (!strcmp(line, "leftovers")) {
          struct Census seen = census(c, 0);
          if (seen.failed) say("leftovers unknown\n", 0, 0);
          // Everything still running, killable or not; the command itself
          // (counted in one or the other while it lives) is not a leftover.
#ifdef __linux__
          else say("leftovers group %ld adopted %ld\n", seen.group + seen.unkillable - seen.self,
                   seen.adopted + seen.adopted_unkillable);
#else
          else say("leftovers group %ld adopted %ld\n", seen.group + seen.unkillable - seen.self, -1);
#endif
        } else if (!strcmp(line, "release")) {
          released = 1;
        } else if (!strcmp(line, "abandon")) {
          // The host has stopped waiting, and closing its end is not its
          // death: stop listening, keep killing the group.
          close(s); s = -1;
          start_custody(&k, 0);
          break;
        }
      }
      if (released) break;
    }
    if (k.active && now_ms() >= k.next && kill_tick(c, &k) && k.custody) break;
    // With the socket closed, the command parent has nothing to do but custody.
    if (s < 0 && !k.active) break;
  }
  // Reap only a command that has ended: one still running here (custody gave
  // up on it, or could not see) must not hold the command parent in a wait
  // for ever. The command parent says so by 125. On Linux the command
  // parent's exit kills it (PDEATHSIG), unless it changed credentials; on
  // macOS it lives on, orphaned to launchd.
  if (c_live(c) != 0) return 125;
  int st, r;
  while ((r = waitpid(c, &st, 0)) < 0 && errno == EINTR) {}
  if (r != c) return 125;
  return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}
