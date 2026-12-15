/* Host test for the request loop of zygiskd/src/zygiskd.c. The daemon
   socket is created in $TEST_DIR, the controller socket and SELinux
   calls are no-ops, and the root implementation is a stub "Magisk".
   Linked with the real zygiskd/src/utils.c for the wire helpers. */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define unix_listener_from_path t_listener
#define unix_datagram_sendto t_sendto
#define set_socket_create_context t_set_context
#define non_blocking_execv t_execv

/* module dir: /data/adb/modules is mapped to $TEST_DIR/modules */
#include <dirent.h>
static const char *t_map(const char *path, char *buf, size_t size);
static DIR *t_opendir(const char *path);
static int t_access(const char *path, int mode);
static int t_open(const char *path, int flags, ...);
#define opendir(p) t_opendir(p)
#define access(p, m) t_access(p, m)
#define open(p, ...) t_open(p, __VA_ARGS__)

/* accept(): the first call can be made to fail with a chosen errno */
static int inject_accept_errno = 0;
static bool break_stdout = false;
static int t_accept(int fd, struct sockaddr *addr, socklen_t *len);
static int t_accept4(int fd, struct sockaddr *addr, socklen_t *len, int flags);
#define accept(fd, a, l) t_accept(fd, a, l)
#define accept4(fd, a, l, f) t_accept4(fd, a, l, f)

#include "../../zygiskd/src/zygiskd.c"

#undef accept
#undef accept4
#undef unix_listener_from_path
int unix_listener_from_path(const char *restrict path);
#undef opendir
#undef access
#undef open

/* kill() of the test's own children: a pid <= 0 (no child) would signal the process group or
   every process of the user; it is never sent, the test ends with 77 */
static int t_kill(pid_t pid, int sig) {
  if (pid <= 0) {
    printf("kill(%d, %d) refused: no child to signal\n", (int)pid, sig);

    _exit(77);
  }

  return kill(pid, sig);
}
#define kill(p, s) t_kill(p, s)

/* fork() of the test's own helpers fails while fail_fork is set (the code under test keeps the real fork) */
static bool fail_fork = false;
static pid_t t_fork(void) {
  if (fail_fork) {
    errno = EAGAIN;

    return -1;
  }

  return fork();
}
#define fork() t_fork()

static const char *t_map(const char *path, char *buf, size_t size) {
  const char *prefix = "/data/adb/modules";
  if (strncmp(path, prefix, strlen(prefix)) != 0) return path;

  snprintf(buf, size, "%s/modules%s", getenv("TEST_DIR"), path + strlen(prefix));

  return buf;
}

static DIR *t_opendir(const char *path) { char b[PATH_MAX]; return opendir(t_map(path, b, sizeof(b))); }
static int t_access(const char *path, int mode) { char b[PATH_MAX]; return access(t_map(path, b, sizeof(b)), mode); }
static int t_open(const char *path, int flags, ...) { char b[PATH_MAX]; return open(t_map(path, b, sizeof(b)), flags); }

/* when set, the companion never answers its handshake: it reads until
   zygiskd closes the channel (at most 30 s), so it does not outlive the case */
static bool stall_companion = false;

/* Stand-in for the companion process: handshake like companion_entry(),
   then for each client fd report through it whether that fd blocks
   without a timeout (ack 1) or not (ack 2 or 3). */
static void fake_companion(int fd) {
  if (stall_companion) {
    char pid_path[PATH_MAX];
    snprintf(pid_path, sizeof(pid_path), "%s/stall.pid", getenv("TEST_DIR"));
    FILE *pf = fopen(pid_path, "w");
    if (pf) { fprintf(pf, "%d\n", (int)getpid()); fclose(pf); }

    alarm(30);
    char c;
    while (read(fd, &c, 1) > 0) {}

    _exit(0);
  }

  char name[257];
  if (read_string(fd, name, sizeof(name)) == -1) _exit(1);
  int lib = read_fd(fd);
  if (lib == -1) _exit(1);
  close(lib);
  if (write_uint8_t(fd, 1) != 1) _exit(1);

  while (1) {
    int client = read_fd(fd);
    if (client == -1) _exit(0);

    struct timeval rcv = { 0 }, snd = { 0 };
    socklen_t len = sizeof(rcv);
    getsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &rcv, &len);
    len = sizeof(snd);
    getsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &snd, &len);

    /* the module keeps the channel: a byte sent later than any timeout must still arrive */
    char c = 0;
    uint8_t ack = 1;
    if (rcv.tv_sec || rcv.tv_usec || snd.tv_sec || snd.tv_usec) ack = 2;
    else if (read(client, &c, 1) != 1 || c != 'x') ack = 3;
    write(client, &ack, 1);
    close(client);
  }
}

/* when set, the process spawning the companion hangs instead (its pid is
   written to $TEST_DIR/spawn.pid) */
static bool hang_spawn = false;

/* fds open when the test binary started (from the caller, not zygiskd) */
static bool open_at_start[256];

/* when set, each companion spawn appends to $TEST_DIR/inherited.txt the
   fds an exec would pass on (no FD_CLOEXEC) besides its own channel */
static bool report_fds = false;

static void report_inherited_fds(char *const argv[]) {
  char list[2048] = "";
  int channel = atoi(argv[2]);
  for (int fd = 3; fd < 256; fd++) {
    int flags = fcntl(fd, F_GETFD);
    if (flags == -1 || (flags & FD_CLOEXEC) || fd == channel || open_at_start[fd]) continue;

    const char *kind = "other";
    int type = 0, listening = 0;
    socklen_t len = sizeof(type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) == 0) {
      struct sockaddr_un name = { 0 };
      socklen_t name_len = sizeof(name);
      len = sizeof(listening);
      if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &len) == 0 && listening) kind = "listener";
      else if (getsockname(fd, (struct sockaddr *)&name, &name_len) == 0 && name_len > sizeof(sa_family_t) && name.sun_path[0]) kind = "client";
      else kind = "socketpair";
    }
    snprintf(list + strlen(list), sizeof(list) - strlen(list), " %d:%s", fd, kind);
  }

  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/inherited.txt", getenv("TEST_DIR"));
  FILE *f = fopen(path, "a");
  if (f) { fprintf(f, "%s:%s\n", argv[0], list); fclose(f); }
}

int t_execv(const char *file, char *const argv[]) {
  (void)file;

  if (report_fds) report_inherited_fds(argv);

  if (hang_spawn) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/spawn.pid", getenv("TEST_DIR"));
    FILE *f = fopen(path, "w");
    if (f) { fprintf(f, "%d\n", (int)getpid()); fclose(f); }
    sleep(30);
  }

  pid_t pid = fork();
  if (pid == -1) return -1;
  if (pid == 0) {
    fake_companion(atoi(argv[2]));

    _exit(0);
  }

  return 0;
}

static int t_accept(int fd, struct sockaddr *addr, socklen_t *len) {
  if (inject_accept_errno != 0) {
    errno = inject_accept_errno;
    inject_accept_errno = 0;

    return -1;
  }

  return accept(fd, addr, len);
}

static int t_accept4(int fd, struct sockaddr *addr, socklen_t *len, int flags) {
  if (inject_accept_errno != 0) {
    errno = inject_accept_errno;
    inject_accept_errno = 0;

    return -1;
  }

  return accept4(fd, addr, len, flags);
}

static char sock_path[PATH_MAX];

/* the real listener, bound at sock_path (relative to $TEST_DIR) */
int t_listener(const char *path) {
  (void)path;

  return unix_listener_from_path(sock_path);
}

/* datagrams to the monitor: appended to datagrams.bin in the daemon's dir ($TEST_DIR) as
   <uint32 length><bytes> when a case asks for them */
static bool record_datagrams = false;

/* when set, every datagram after the first (the start info) takes this long to send, like a
   monitor whose queue is full (the real send waits up to ZYGISKD_PEER_TIMEOUT_MS) */
static int slow_datagram_ms = 0;

void t_sendto(const char *path, const void *buf, size_t len) {
  (void)path;
  static int sent = 0;
  if (slow_datagram_ms > 0 && sent++ > 0) usleep((useconds_t)slow_datagram_ms * 1000);
  if (!record_datagrams) return;

  FILE *f = fopen("datagrams.bin", "ab");
  if (f == NULL) return;
  uint32_t n = (uint32_t)len;
  fwrite(&n, sizeof(n), 1, f);
  fwrite(buf, 1, len, f);
  fclose(f);
}
void t_set_context(const char *context) { (void)context; }

int __system_property_get(const char *name, char *value) { (void)name; value[0] = '\0'; return 0; }

void get_impl(struct root_impl *uimpl) { uimpl->impl = Magisk; uimpl->variant = 0; }
bool uid_granted_root(uid_t uid) { (void)uid; return false; }
bool uid_should_umount(uid_t uid, const char *const process) { (void)uid; (void)process; return false; }
bool uid_is_manager(uid_t uid) { (void)uid; return false; }
void root_impl_cleanup(void) {}

static int connect_daemon(void) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd == -1) return -1;

  struct timeval tv = { .tv_sec = 5 };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  struct sockaddr_un addr = { .sun_family = AF_UNIX };
  strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == -1) {
    close(fd);

    return -1;
  }

  return fd;
}

/* GetInfo must answer with Magisk flags, the daemon pid and 0 modules */
static int get_info_ok(pid_t daemon) {
  int fd = connect_daemon();
  if (fd == -1) {
    printf("connect: %s\n", strerror(errno));

    return 0;
  }

  uint8_t action = GetInfo;
  uint32_t flags = 0, pid = 0;
  size_t count = 1;
  int ok = write(fd, &action, 1) == 1 &&
           read(fd, &flags, sizeof(flags)) == (ssize_t)sizeof(flags) &&
           read(fd, &pid, sizeof(pid)) == (ssize_t)sizeof(pid) &&
           read(fd, &count, sizeof(count)) == (ssize_t)sizeof(count) &&
           flags == PROCESS_ROOT_IS_MAGISK && pid == (uint32_t)daemon && count == 0;
  if (!ok) printf("GetInfo reply: flags %u pid %u count %zu\n", flags, pid, count);

  close(fd);

  return ok;
}

/* a client that connects and leaves without a request must not stop the daemon */
static int test_survives_empty_client(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  mkdir(dir, 0700);
  /* relative path: $TEST_DIR can exceed sun_path */
  if (chdir(dir) == -1) return 2;
  snprintf(sock_path, sizeof(sock_path), "cp.sock");
  unlink(sock_path);

  pid_t daemon = fork();
  if (daemon == -1) return 2;
  if (daemon == 0) {
    alarm(20);

    char *argv[] = { "zygiskd", NULL };
    zygiskd_start(argv);

    _exit(0);
  }

  int result = 1;
  for (int i = 0; i < 100 && access(sock_path, F_OK) != 0; i++) usleep(50000);

  if (!get_info_ok(daemon)) {
    printf("daemon did not answer the first request\n");

    goto out;
  }

  int fd = connect_daemon();
  if (fd == -1) goto out;
  close(fd);

  usleep(200000);

  if (!get_info_ok(daemon)) {
    printf("daemon stopped serving after a client left without a request\n");

    goto out;
  }

  result = 0;

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

static pid_t start_daemon(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return -1;
  mkdir(dir, 0700);
  /* relative path: $TEST_DIR can exceed sun_path */
  if (chdir(dir) == -1) return -1;
  snprintf(sock_path, sizeof(sock_path), "cp.sock");
  unlink(sock_path);

  pid_t daemon = fork();
  /* no daemon: the callers' kill(daemon) must never become kill(-1) */
  if (daemon == -1) exit(2);
  if (daemon == 0) {
    alarm(20);

    /* stdout open read-only: every log printf fails and sets errno */
    if (break_stdout) {
      int ro = open("/dev/null", O_RDONLY);
      dup2(ro, STDOUT_FILENO);
    }

    char *argv[] = { "zygiskd", NULL };
    zygiskd_start(argv);

    _exit(0);
  }

  for (int i = 0; i < 100 && access(sock_path, F_OK) != 0; i++) usleep(50000);

  /* never listened (nothing removes the socket file once bound): a fixture error, never a
     daemon that "ended" the way an accept() error case expects */
  if (access(sock_path, F_OK) != 0) {
    printf("stand-in zygiskd never listened on %s\n", sock_path);

    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return -1;
  }

  return daemon;
}

/* accept() failing with <err> first: transient errors keep the daemon
   serving, others still end it */
static int accept_error(int err, bool should_survive) {
  inject_accept_errno = err;

  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  if (should_survive) {
    /* the injected failure happens on the first accept, before this request */
    if (get_info_ok(daemon)) result = 0;
    else printf("daemon stopped after accept() failed with %s\n", strerror(err));
  } else {
    int status = 0;
    pid_t done = 0;
    for (int i = 0; i < 100 && (done = waitpid(daemon, &status, WNOHANG)) == 0; i++) usleep(50000);
    /* ended by the failed accept(): a normal exit, not a crash */
    if (done == daemon && WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
    if (done == daemon) { printf("daemon ended with status 0x%x after accept() failed with %s\n", status, strerror(err)); return 1; }

    printf("daemon kept running after accept() failed with %s\n", strerror(err));
  }

  kill(daemon, SIGKILL);
  waitpid(daemon, NULL, 0);

  return result;
}

#ifndef ZYGISKD_PEER_TIMEOUT_MS
#define ZYGISKD_PEER_TIMEOUT_MS 10000
#endif

/* a client stuck before (or in the middle of) its request is dropped
   after the timeout, and the next client is served */
static int stalled_client(bool mid_request) {
  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  int stuck = connect_daemon();
  if (stuck == -1) goto out;
  if (mid_request) {
    uint8_t action = GetProcessFlags;
    if (write(stuck, &action, 1) != 1) goto out;
  }

  if (get_info_ok(daemon)) result = 0;
  else printf("daemon did not serve the next client while one was stuck\n");

  close(stuck);

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* true once the process is gone or a zombie (exited, waiting for its reaper) */
static bool pid_exited(pid_t pid) {
  char path[64];
  snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
  FILE *f = fopen(path, "r");
  if (f == NULL) return true;

  char state = '?';
  int n = fscanf(f, "%*d (%*[^)]) %c", &state);
  fclose(f);

  return n == 1 && (state == 'Z' || state == 'X');
}

/* a companion that never answers its handshake: the request fails like a
   failed spawn (answer 0), within about one timeout */
static int companion_handshake_stalls(bool check_end) {
  alarm(5);
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/modules", dir); mkdir(dir, 0700); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk/" ARCH_STR ".so", dir);
  FILE *f = fopen(path, "w");
  if (f == NULL) return 2;
  fclose(f);
  /* the earlier case in this dir left its companion's pid: only this case's may count */
  snprintf(path, sizeof(path), "%s/stall.pid", dir);
  unlink(path);

  stall_companion = true;
  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  int fd = connect_daemon();
  if (fd == -1) goto out;

  uint8_t action = RequestCompanionSocket;
  size_t index = 0;
  if (write(fd, &action, 1) != 1 || write(fd, &index, sizeof(index)) != (ssize_t)sizeof(index)) goto out;

  uint8_t ack = 9;
  if (read(fd, &ack, 1) == 1 && ack == 0) result = 0;
  else printf("answer %u, expected 0\n", ack);
  close(fd);

  /* the stalled companion ends once zygiskd gives up on it and closes its
     end of the channel, while zygiskd itself keeps running */
  if (result == 0 && check_end) {
    snprintf(path, sizeof(path), "%s/stall.pid", dir);
    FILE *pf = fopen(path, "r");
    int cpid = 0;
    if (pf == NULL || fscanf(pf, "%d", &cpid) != 1 || cpid <= 0) {
      printf("stalled companion wrote no pid\n");
      result = 1;
    } else {
      alarm(5);
      int waited = 0;
      while (!pid_exited((pid_t)cpid) && waited < 2000) { usleep(20000); waited += 20; }
      if (!pid_exited((pid_t)cpid)) {
        printf("stalled companion %d still running 2 s after zygiskd gave up on it\n", cpid);
        kill((pid_t)cpid, SIGKILL);
        result = 1;
      } else if (pid_exited(daemon)) {
        printf("zygiskd ended: the companion's end proves nothing\n");
        result = 1;
      }
    }
    if (pf) fclose(pf);
  }

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* a companion spawn that never finishes: the request fails like a spawn
   that failed (answer 0) within about one timeout, and the stuck process is gone */
static int companion_spawn_hangs(void) {
  alarm(5);
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/modules", dir); mkdir(dir, 0700); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk/" ARCH_STR ".so", dir);
  FILE *f = fopen(path, "w");
  if (f == NULL) return 2;
  fclose(f);
  snprintf(path, sizeof(path), "%s/spawn.pid", dir);
  unlink(path);

  hang_spawn = true;
  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  int fd = connect_daemon();
  if (fd == -1) goto out;

  uint8_t action = RequestCompanionSocket;
  size_t index = 0;
  if (write(fd, &action, 1) != 1 || write(fd, &index, sizeof(index)) != (ssize_t)sizeof(index)) goto out;

  uint8_t ack = 9;
  if (read(fd, &ack, 1) != 1 || ack != 0) { printf("answer %u, expected 0\n", ack); goto out; }
  close(fd);

  f = fopen(path, "r");
  int pid = 0;
  if (f) { if (fscanf(f, "%d", &pid) != 1) pid = 0; fclose(f); }
  if (pid > 0 && kill(pid, 0) == -1 && errno == ESRCH) result = 0;
  else printf("spawning process %d still exists\n", pid);

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* the client fd handed to a module companion carries no timeout */
static int companion_channel_untimed(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/modules", dir); mkdir(dir, 0700); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk", dir); mkdir(path, 0700);
  snprintf(path, sizeof(path), "%s/modules/example/zygisk/" ARCH_STR ".so", dir);
  FILE *f = fopen(path, "w");
  if (f == NULL) return 2;
  fclose(f);

  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  int fd = connect_daemon();
  if (fd == -1) goto out;

  uint8_t action = RequestCompanionSocket;
  size_t index = 0;
  if (write(fd, &action, 1) != 1 || write(fd, &index, sizeof(index)) != (ssize_t)sizeof(index)) goto out;

  /* longer than the timeout of this build */
  usleep((ZYGISKD_PEER_TIMEOUT_MS * 2 + 100) * 1000);
  if (write(fd, "x", 1) != 1) goto out;

  uint8_t ack = 0;
  if (read(fd, &ack, 1) == 1 && ack == 1) result = 0;
  else printf("companion ack %u (2: fd carries a timeout, 3: channel closed by a timeout)\n", ack);

  close(fd);

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* a module dir with <n> zygisk modules for this ABI */
static int make_modules(int n) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return -1;
  char path[PATH_MAX];
  mkdir(dir, 0700);
  snprintf(path, sizeof(path), "%s/modules", dir); mkdir(path, 0700);
  for (int i = 0; i < n; i++) {
    snprintf(path, sizeof(path), "%s/modules/example%d", dir, i); mkdir(path, 0700);
    snprintf(path, sizeof(path), "%s/modules/example%d/zygisk", dir, i); mkdir(path, 0700);
    snprintf(path, sizeof(path), "%s/modules/example%d/zygisk/" ARCH_STR ".so", dir, i);
    FILE *f = fopen(path, "w");
    if (f == NULL) return -1;
    fclose(f);
  }

  return 0;
}

static size_t module_count(void) {
  int fd = connect_daemon();
  if (fd == -1) return (size_t)-1;
  uint8_t action = GetInfo;
  uint32_t flags = 0, pid = 0;
  size_t count = (size_t)-1;
  if (write(fd, &action, 1) != 1 || read(fd, &flags, 4) != 4 || read(fd, &pid, 4) != 4 || read(fd, &count, sizeof(count)) != (ssize_t)sizeof(count)) count = (size_t)-1;
  close(fd);

  return count;
}

/* a request whose client gave up (closed) before zygiskd got to it is not
   carried out: while one client stalls the daemon, another sends a request
   and closes */
static int gone_client(bool remove_module) {
  alarm(10);
  if (make_modules(2) == -1) return 2;

  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  /* other cases of this binary may have left modules in the shared dir */
  size_t before = module_count();

  int stall = connect_daemon();
  if (stall == -1) goto out;

  int gone = connect_daemon();
  if (gone == -1) goto out;
  if (remove_module) {
    uint8_t action = RemoveModule;
    size_t index = 0;
    if (write(gone, &action, 1) != 1 || write(gone, &index, sizeof(index)) != (ssize_t)sizeof(index)) goto out;
  } else {
    uint8_t action = GetProcessFlags;
    uint32_t uid = 10123;
    if (write(gone, &action, 1) != 1 || write(gone, &uid, 4) != 4 || write_string(gone, "com.example.gone") == -1) goto out;
  }
  close(gone);
  close(stall);

  usleep((ZYGISKD_PEER_TIMEOUT_MS * 2 + 100) * 1000);

  if (remove_module) {
    size_t count = module_count();
    /* (size_t)-1: the daemon did not answer, which is no pass */
    if (count == before && before >= 2 && before != (size_t)-1) result = 0;
    else printf("%zu module(s) left, expected %zu\n", count, before);
  } else {
    int fd = connect_daemon();
    if (fd == -1) goto out;
    uint8_t action = GetProcessFlags;
    uint32_t uid = 10124, flags = 0;
    if (write(fd, &action, 1) == 1 && write(fd, &uid, 4) == 4 && write_string(fd, "com.example.live") != -1 &&
        read(fd, &flags, 4) == 4 && (flags & PROCESS_IS_FIRST_STARTED)) result = 0;
    else printf("first live client got flags 0x%x without PROCESS_IS_FIRST_STARTED\n", flags);
    close(fd);
  }

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* the recorded DAEMON_SET_INFO datagrams: how many, and the module names of the last one
   joined with ',' (-1: no record file or a malformed record) */
static int last_set_info(int *infos, uint32_t *count, char *names, size_t size) {
  *infos = 0; *count = 0; names[0] = '\0';
  FILE *f = fopen("datagrams.bin", "rb");
  if (f == NULL) return -1;

  int rc = 0;
  uint32_t n = 0;
  static char buf[65536];
  while (fread(&n, sizeof(n), 1, f) == 1) {
    if (n > sizeof(buf) || fread(buf, 1, n, f) != n) { rc = -1; break; }
    if (n < sizeof(struct rzd_msg_header)) { rc = -1; break; }

    struct rzd_msg_header *hdr = (struct rzd_msg_header *)buf;
    if (hdr->cmd != DAEMON_SET_INFO) continue;
    if (n < sizeof(struct rzd_msg_header) + sizeof(struct rzd_info_payload)) { rc = -1; break; }

    struct rzd_info_payload *info = (struct rzd_info_payload *)hdr->data;
    (*infos)++;
    *count = info->modules_count;
    names[0] = '\0';
    const char *p = info->data, *end = buf + n;
    for (uint32_t i = 0; i < info->modules_count && p < end; i++) {
      if (i > 0) strncat(names, ",", size - strlen(names) - 1);
      strncat(names, p, size - strlen(names) - 1);
      p += strnlen(p, (size_t)(end - p)) + 1;
    }
  }
  fclose(f);

  return rc;
}

enum remove_mode { REMOVE_PLAIN, REMOVE_SLOW_MONITOR, REMOVE_ANSWER_LOST };

/* a module removed with RemoveModule (it failed to load in zygote) is also dropped from
   the list the monitor shows: zygiskd sends a new DAEMON_SET_INFO without it.
   REMOVE_SLOW_MONITOR: that datagram takes 1.5 s to send, the answer still comes at once
   (zygote waits for it no longer than zygiskd may wait on the monitor).
   REMOVE_ANSWER_LOST: the client takes in no answer (shutdown of its read side, so it
   has not left), the info is still sent. */
static int remove_module_updates_monitor(enum remove_mode mode) {
  alarm(10);
  if (make_modules(2) == -1) return 2;
  const char *dir = getenv("TEST_DIR");
  char record[PATH_MAX];
  snprintf(record, sizeof(record), "%s/datagrams.bin", dir);
  unlink(record);

  record_datagrams = true;
  if (mode == REMOVE_SLOW_MONITOR) slow_datagram_ms = 1500;
  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 2;
  int infos = 0;
  uint32_t before = 0, after = 0;
  char first[1024], last[1024];
  /* the start info is sent before the listener exists, so it is recorded by now */
  if (last_set_info(&infos, &before, first, sizeof(first)) == -1 || infos != 1 || before < 2) {
    printf("start info: %d DAEMON_SET_INFO datagram(s) listing %u module(s)\n", infos, before);
    goto out;
  }

  int fd = connect_daemon();
  if (fd == -1) goto out;
  uint8_t action = RemoveModule, ack = 0;
  size_t index = 0;
  if (write(fd, &action, 1) != 1 || write(fd, &index, sizeof(index)) != (ssize_t)sizeof(index)) { close(fd); goto out; }
  if (mode == REMOVE_ANSWER_LOST) {
    if (shutdown(fd, SHUT_RD) == -1) { close(fd); goto out; }
  } else {
    long long asked = monotonic_ms();
    if (read(fd, &ack, 1) != 1 || ack != 1) {
      printf("RemoveModule 0 answered %u\n", ack);
      close(fd);
      goto out;
    }
    long long waited = monotonic_ms() - asked;
    if (mode == REMOVE_SLOW_MONITOR && waited >= 750) {
      printf("the RemoveModule answer came after %lld ms: it waited for the datagram to the monitor\n", waited);
      close(fd);
      result = 1;
      goto out;
    }
  }

  /* the lost answer's client stays connected until the request was handled (a client that
     left first is ignored, gone_client_remove_module): up to 3 s for the second info */
  if (mode == REMOVE_ANSWER_LOST) {
    for (int i = 0; i < 150; i++) {
      int seen = 0; uint32_t c = 0; char n[16];
      if (last_set_info(&seen, &c, n, sizeof(n)) == 0 && seen >= 2) break;
      usleep(20000);
    }
  }
  close(fd);

  /* the info goes out after the answer: the next request on the serial loop is read
     only once it is sent */
  if (module_count() != before - 1) { printf("module count after RemoveModule is not %u\n", before - 1); goto out; }

  result = 1;
  if (last_set_info(&infos, &after, last, sizeof(last)) == -1) { printf("malformed datagram record\n"); goto out; }

  const char *want = strchr(first, ',') + 1;
  if (infos == 2 && after == before - 1 && strcmp(last, want) == 0) result = 0;
  else printf("%d DAEMON_SET_INFO datagram(s), the last listing %u module(s) \"%s\"; expected 2, the last listing %u: \"%s\"\n", infos, after, last, before - 1, want);

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* a module companion inherits no zygiskd fd but its own channel: not the
   listener, not the client whose request spawned it, not the daemon end
   of an earlier companion */
static int companion_inherits_no_fds(void) {
  alarm(10);
  if (make_modules(2) == -1) return 2;

  char report[PATH_MAX];
  snprintf(report, sizeof(report), "%s/inherited.txt", getenv("TEST_DIR"));
  unlink(report);

  report_fds = true;
  pid_t daemon = start_daemon();
  if (daemon == -1) return 2;

  int result = 1;
  for (size_t index = 0; index < 2; index++) {
    int fd = connect_daemon();
    if (fd == -1) goto out;

    uint8_t action = RequestCompanionSocket;
    if (write(fd, &action, 1) != 1 || write(fd, &index, sizeof(index)) != (ssize_t)sizeof(index)) goto out;
    if (write(fd, "x", 1) != 1) goto out;

    uint8_t ack = 0;
    if (read(fd, &ack, 1) != 1 || ack != 1) { printf("companion %zu ack %u\n", index, ack); close(fd); goto out; }
    close(fd);
  }

  char got[4096] = { 0 };
  FILE *f = fopen(report, "r");
  if (f == NULL) { printf("no report written\n"); goto out; }
  fread(got, 1, sizeof(got) - 1, f);
  fclose(f);

  int lines = 0, clean = 0;
  for (char *line = got; *line; ) {
    char *nl = strchr(line, '\n');
    if (nl == NULL) break;
    lines++;
    if (nl > line && nl[-1] == ':') clean++;
    line = nl + 1;
  }

  if (lines == 2 && clean == 2) result = 0;
  else printf("fds a companion exec would inherit (fd:kind):\n%s", got);

  out:
    kill(daemon, SIGKILL);
    waitpid(daemon, NULL, 0);

    return result;
}

/* zygiskd's stdout is a file (fully buffered, zygiskd never sets a buffer mode) and holds a line
   not yet written when a companion is spawned: the line reaches the file once, the forked
   child does not write its copy of the buffer too */
static int spawn_writes_pending_output_once(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  mkdir(dir, 0700);
  if (chdir(dir) == -1) return 2;

  pid_t c = fork();
  if (c == -1) return 2;
  if (c == 0) {
    alarm(10);
    int out = open("spawn-stdout", O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (out == -1 || dup2(out, STDOUT_FILENO) == -1) _exit(2);
    close(out);
    static char buf[4096];
    setvbuf(stdout, buf, _IOFBF, sizeof(buf));
    printf("pending line\n");

    int lib = open("/dev/null", O_RDONLY);
    char *argv[] = { "zygiskd", NULL };
    int fd = spawn_companion(argv, "example", lib);
    fflush(stdout);

    _exit(fd >= 0 ? 0 : 3);
  }

  int status = 0;
  if (waitpid(c, &status, 0) != c) return 2;

  char text[4096] = { 0 };
  FILE *f = fopen("spawn-stdout", "r");
  if (f == NULL) return 2;
  size_t n = fread(text, 1, sizeof(text) - 1, f);
  fclose(f);
  text[n] = '\0';

  int lines = 0;
  for (const char *p = text; (p = strstr(p, "pending line\n")) != NULL; p++) lines++;
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0 && lines == 1) return 0;

  printf("child status 0x%x, pending line written %d time(s)\n", status, lines);

  return 1;
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;

  setvbuf(stdout, NULL, _IONBF, 0);

  for (int fd = 3; fd < 256; fd++) open_at_start[fd] = fcntl(fd, F_GETFD) != -1;

  if (strcmp(argv[1], "companion_inherits_no_fds") == 0) return companion_inherits_no_fds();
  if (strcmp(argv[1], "survives_empty_client") == 0) return test_survives_empty_client();
  if (strcmp(argv[1], "spawn_writes_pending_output_once") == 0) return spawn_writes_pending_output_once();
  /* a daemon that could not be forked: the case ends with 2, nothing is signalled (77) */
  if (strcmp(argv[1], "start_daemon_fork_fails") == 0) {
    pid_t c = fork();
    if (c == -1) return 2;
    if (c == 0) {
      fail_fork = true;

      _exit(accept_error(ECONNABORTED, true));
    }

    int status = 0;
    if (waitpid(c, &status, 0) != c) return 2;
    if (WIFEXITED(status) && WEXITSTATUS(status) == 2) return 0;

    printf("child status 0x%x\n", status);

    return 1;
  }
  if (strcmp(argv[1], "accept_econnaborted") == 0) return accept_error(ECONNABORTED, true);
  if (strcmp(argv[1], "accept_eintr") == 0) return accept_error(EINTR, true);
  if (strcmp(argv[1], "accept_emfile_exits") == 0) return accept_error(EMFILE, false);
  if (strcmp(argv[1], "accept_enfile_exits") == 0) return accept_error(ENFILE, false);
  if (strcmp(argv[1], "accept_einval_exits") == 0) return accept_error(EINVAL, false);
  if (strcmp(argv[1], "stalled_client_before_request") == 0) return stalled_client(false);
  if (strcmp(argv[1], "stalled_client_mid_request") == 0) return stalled_client(true);
  if (strcmp(argv[1], "companion_channel_untimed") == 0) return companion_channel_untimed();
  if (strcmp(argv[1], "companion_spawn_hangs") == 0) return companion_spawn_hangs();
  if (strcmp(argv[1], "gone_client_remove_module") == 0) return gone_client(true);
  if (strcmp(argv[1], "remove_module_updates_monitor") == 0) return remove_module_updates_monitor(REMOVE_PLAIN);
  if (strcmp(argv[1], "remove_module_answer_first") == 0) return remove_module_updates_monitor(REMOVE_SLOW_MONITOR);
  if (strcmp(argv[1], "remove_module_answer_lost") == 0) return remove_module_updates_monitor(REMOVE_ANSWER_LOST);
  if (strcmp(argv[1], "gone_client_process_flags") == 0) return gone_client(false);
  if (strcmp(argv[1], "companion_handshake_stalls") == 0) return companion_handshake_stalls(false);
  if (strcmp(argv[1], "companion_handshake_stalls_ends") == 0) return companion_handshake_stalls(true);
  if (strcmp(argv[1], "accept_econnaborted_log_fails") == 0) {
    break_stdout = true;

    return accept_error(ECONNABORTED, true);
  }

  return 2;
}
