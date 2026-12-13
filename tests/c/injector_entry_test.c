/* Host test for entry() of loader/src/injector/entry.c, the function the tracer calls in zygote
   after injecting libzygisk.so. The stat of the module library, the PLT hooks, the stale
   ptrace message clear and the zygiskd call are stand-ins that record what entry() did. */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#define ZKSU_VERSION "test"

static int t_stat(const char *path, struct stat *st);
#define stat(p, s) t_stat(p, s)

#include "../../loader/src/injector/entry.c"

#undef stat

void *start_addr = NULL;
size_t block_size = 0;
dev_t self_dev = 0;
ino_t self_ino = 0;

static int hooked = 0, cleared = 0;

static int t_stat(const char *path, struct stat *st) {
  (void)path;
  memset(st, 0, sizeof(*st));
  st->st_dev = 1;
  st->st_ino = 2;

  return 0;
}

void hook_functions(void) {
  hooked++;
}

void perform_ptrace_message_clear(void) {
  cleared++;
}

bool rezygiskd_zygote_injected() {
  return true;
}

/* the tracer's 4th argument says whether zygote holds a stale ptrace message: only then is
   the seccomp event that clears it sent (a needless filter is visible to apps) */
static int test_clear(int flag) {
  char block[16];
  entry(block, sizeof(block), 0, flag);
  if (hooked == 1 && cleared == (flag ? 1 : 0)) return 0;

  printf("4th argument %d: hook_functions ran %d time(s), the ptrace message clear %d time(s)\n", flag, hooked, cleared);

  return 1;
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  if (strcmp(argv[1], "stale_message_cleared") == 0) return test_clear(1);
  if (strcmp(argv[1], "no_message_no_clear") == 0) return test_clear(0);

  return 2;
}
