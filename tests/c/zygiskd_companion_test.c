/* Host test for the client loop of zygiskd/src/companion.c. The module
   library is not loaded: dlopen/dlsym return a stub entry. Linked with
   the real zygiskd/src/utils.c for the wire helpers. */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>

/* when set, the module entry answers its client '1' if this fd (the
   companion's channel to zygiskd) is close-on-exec, else '0' */
static int report_cloexec_of = -1;
static void t_entry(int fd) {
  if (report_cloexec_of < 0) return;

  int flags = fcntl(report_cloexec_of, F_GETFD);
  char c = (flags != -1 && (flags & FD_CLOEXEC)) ? '1' : '0';
  if (write(fd, &c, 1) != 1) return;
}

#define dlopen(p, f) ((void)(p), (void)(f), (void *)1)
#define dlsym(h, s) ((void)(h), (void)(s), (void *)t_entry)
#define dlclose(h) ((void)(h), 0)

#include "../../zygiskd/src/companion.c"

int __system_property_get(const char *name, char *value) { (void)name; value[0] = '\0'; return 0; }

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

static int send_client(int daemon_fd, int *peer) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return -1;

  struct timeval tv = { .tv_sec = 5 };
  setsockopt(sv[1], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  if (write_fd(daemon_fd, sv[0]) == -1) {
    close(sv[0]);
    close(sv[1]);

    return -1;
  }
  close(sv[0]);
  *peer = sv[1];

  return 0;
}

/* a client gone before its acknowledgement must not end the companion */
static int test_survives_gone_client(void) {
  signal(SIGPIPE, SIG_IGN);

  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return 2;

  pid_t companion = fork();
  if (companion == -1) return 2;
  if (companion == 0) {
    alarm(20);
    close(sv[0]);
    companion_entry(sv[1]);

    _exit(0);
  }
  close(sv[1]);

  int result = 1;
  int lib = open("/dev/null", O_RDONLY);
  uint8_t ack = 0;
  if (write_string(sv[0], "example") == -1 || write_fd(sv[0], lib) == -1 ||
      read(sv[0], &ack, 1) != 1 || ack != 1) {
    printf("companion did not accept the module\n");

    goto out;
  }

  int gone = -1;
  if (send_client(sv[0], &gone) == -1) goto out;
  close(gone);

  usleep(200000);

  int peer = -1;
  ack = 0;
  if (send_client(sv[0], &peer) == -1 || read(peer, &ack, 1) != 1 || ack != 1) {
    printf("companion stopped serving after a client left before its acknowledgement\n");

    goto out;
  }

  result = 0;

  out:
    kill(companion, SIGKILL);
    waitpid(companion, NULL, 0);

    return result;
}

/* zygiskd starts the companion with its channel open across exec; a
   program the module companion starts must not inherit it */
static int test_channel_cloexec(void) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return 2;

  pid_t companion = fork();
  if (companion == -1) return 2;
  if (companion == 0) {
    alarm(20);
    close(sv[0]);
    report_cloexec_of = sv[1];
    companion_entry(sv[1]);

    _exit(0);
  }
  close(sv[1]);

  int result = 1;
  int lib = open("/dev/null", O_RDONLY);
  uint8_t ack = 0;
  int peer = -1;
  char c = 0;
  if (write_string(sv[0], "example") == -1 || write_fd(sv[0], lib) == -1 ||
      read(sv[0], &ack, 1) != 1 || ack != 1 ||
      send_client(sv[0], &peer) == -1 || read(peer, &ack, 1) != 1 || read(peer, &c, 1) != 1) {
    printf("companion did not serve the client\n");

    goto out;
  }

  if (c == '1') result = 0;
  else printf("the companion's channel to zygiskd is inherited across exec\n");

  out:
    kill(companion, SIGKILL);
    waitpid(companion, NULL, 0);

    return result;
}

#ifndef ZYGISKD_PEER_TIMEOUT_MS
#define ZYGISKD_PEER_TIMEOUT_MS 10000
#endif

/* zygiskd never sends the handshake: the companion gives up and exits in time */
static int test_handshake_never_comes(void) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return 2;

  pid_t companion = fork();
  if (companion == -1) return 2;
  if (companion == 0) {
    alarm(20);
    close(sv[0]);
    companion_entry(sv[1]);

    _exit(0);
  }
  close(sv[1]);

  int status = 0;
  for (int i = 0; i < 300; i++) {
    /* gave up and returned (exit 0), not a crash */
    if (waitpid(companion, &status, WNOHANG) == companion) {
      if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
      printf("companion ended with status 0x%x\n", status);
      return 1;
    }
    usleep(10000);
  }

  printf("companion still waiting for its handshake after 3 s\n");
  kill(companion, SIGKILL);
  waitpid(companion, NULL, 0);
  close(sv[0]);

  return 1;
}

/* after the handshake the companion idles longer than the limit and still
   serves the next client */
static int test_idle_longer_than_limit(void) {
  signal(SIGPIPE, SIG_IGN);

  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return 2;

  pid_t companion = fork();
  if (companion == -1) return 2;
  if (companion == 0) {
    alarm(20);
    close(sv[0]);
    companion_entry(sv[1]);

    _exit(0);
  }
  close(sv[1]);

  int result = 1;
  int lib = open("/dev/null", O_RDONLY);
  uint8_t ack = 0;
  if (write_string(sv[0], "example") == -1 || write_fd(sv[0], lib) == -1 || read(sv[0], &ack, 1) != 1 || ack != 1) goto out;

  usleep((ZYGISKD_PEER_TIMEOUT_MS * 3 + 100) * 1000);

  int peer = -1;
  ack = 0;
  if (send_client(sv[0], &peer) == 0 && read(peer, &ack, 1) == 1 && ack == 1) result = 0;
  else printf("companion did not serve a client after idling\n");

  out:
    kill(companion, SIGKILL);
    waitpid(companion, NULL, 0);

    return result;
}

/* a module entry that leaves the client fd alone: the companion says it closes the fd, and does */
static int test_unchanged_fd_closed(void) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) return 2;

  struct companion_module_thread_args *args = malloc(sizeof(*args));
  if (!args) return 2;
  args->fd = sv[1];
  args->entry = t_entry;

  /* the zygiskd LOG macros also print to stdout: a file catches them */
  char path[] = "companion-log.XXXXXX";
  int log_fd = mkstemp(path);
  if (log_fd == -1) return 2;
  unlink(path);
  fflush(stdout);
  int saved = dup(STDOUT_FILENO);
  dup2(log_fd, STDOUT_FILENO);
  entry_thread(args);
  fflush(stdout);
  dup2(saved, STDOUT_FILENO);
  close(saved);

  char text[512] = { 0 };
  pread(log_fd, text, sizeof(text) - 1, 0);
  close(log_fd);

  bool said = strstr(text, " - Client fd unchanged after module entry, closing it") != NULL;
  bool closed = fcntl(sv[1], F_GETFD) == -1 && errno == EBADF;
  if (said && closed) return 0;

  printf("logged: \"%s\", fd closed: %d\n", text, closed);

  return 1;
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;

  setvbuf(stdout, NULL, _IONBF, 0);

  if (strcmp(argv[1], "survives_gone_client") == 0) return test_survives_gone_client();
  if (strcmp(argv[1], "channel_cloexec") == 0) return test_channel_cloexec();
  if (strcmp(argv[1], "unchanged_fd_closed") == 0) return test_unchanged_fd_closed();

  if (strcmp(argv[1], "handshake_never_comes") == 0) return test_handshake_never_comes();
  if (strcmp(argv[1], "idle_longer_than_limit") == 0) return test_idle_longer_than_limit();
  /* no companion started: the case gives up (2) without signalling anything */
  if (strcmp(argv[1], "idle_fork_fails") == 0) {
    fail_fork = true;

    return test_idle_longer_than_limit() == 2 ? 0 : 1;
  }
  return 2;
}
