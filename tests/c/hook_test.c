/* Host tests for loader/src/injector/hook.c, built against the test-only
   tests/c/include/jni.h. JNIEnv is a fake function table, the module
   loader, PLT hook library and daemon calls are stand-ins, and
   pthread_mutex_lock can run another registration first, the way a
   second thread could between the capacity check and the lock. */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#undef sigmask

/* malloc: with poison_malloc set, a new module table holds stale module
   entries like reused heap memory */
static bool poison_malloc = false;
static void *t_malloc(size_t size);
#define malloc(n) t_malloc(n)

static int t_mutex_lock(pthread_mutex_t *m);
#define pthread_mutex_lock(m) t_mutex_lock(m)

/* realloc: with fail_realloc set, every call fails like out of memory */
static bool fail_realloc = false;
static void *t_realloc(void *p, size_t size);
#define realloc(p, n) t_realloc(p, n)

/* mmap/mremap: fail_mremap_call fails that call (counted in mremap_calls), fail_fixed_mmap fails
   a MAP_FIXED map, and misplace_hinted_mmap places one hinted reservation away from its hint
   (at misplaced_at), the ways the kernel can refuse or move them; with no_hinted_mmap set a
   reservation at a hint ends the test (none is made under an unlimited stack limit) */
static int fail_mremap_call = 0, mremap_calls = 0;
static bool fail_fixed_mmap = false, misplace_hinted_mmap = false, no_hinted_mmap = false;
static uintptr_t misplaced_at = 0;
static void *t_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off);
static void *t_mremap(void *old, size_t old_len, size_t new_len, int flags, void *new_addr);
#define mmap(a, l, p, f, fd, o) t_mmap(a, l, p, f, fd, o)
#define mremap(o, ol, nl, f, n) t_mremap(o, ol, nl, f, n)

/* fdsan: with has_fdsan set dlsym finds bionic's four functions, and close() of a fd another
   owner tagged ends the test while the level is fatal (3), like bionic's fdsan.cpp */
static bool has_fdsan = false;
static int fdsan_level = 3;
static uint64_t fdsan_tags[1024];
static void *t_dlsym(void *handle, const char *name);
static int t_close(int fd);
#define dlsym(h, n) t_dlsym(h, n)
#define close(fd) t_close(fd)

#include "../../loader/src/injector/hook.c"

#undef dlsym
#undef close
#undef pthread_mutex_lock
#undef malloc
#undef realloc
#undef mmap
#undef mremap

static int t_fdsan_get_error_level(void) { return fdsan_level; }
static int t_fdsan_set_error_level(int level) { int old = fdsan_level; fdsan_level = level; return old; }
static uint64_t t_fdsan_get_owner_tag(int fd) { return fdsan_tags[fd]; }
static int t_fdsan_close_with_tag(int fd, uint64_t tag) {
  if (fdsan_tags[fd] == tag) fdsan_tags[fd] = 0;
  else if (fdsan_level == 3) {
    printf("fdsan abort: fd %d closed with tag %#llx, owned by %#llx\n", fd, (unsigned long long)tag, (unsigned long long)fdsan_tags[fd]);
    fflush(stdout);

    _exit(1);
  }

  return close(fd);
}

static int t_close(int fd) { return has_fdsan ? t_fdsan_close_with_tag(fd, 0) : close(fd); }

static void *t_dlsym(void *handle, const char *name) {
  if (has_fdsan) {
    if (strcmp(name, "android_fdsan_get_error_level") == 0) return (void *)t_fdsan_get_error_level;
    if (strcmp(name, "android_fdsan_set_error_level") == 0) return (void *)t_fdsan_set_error_level;
    if (strcmp(name, "android_fdsan_get_owner_tag") == 0) return (void *)t_fdsan_get_owner_tag;
    if (strcmp(name, "android_fdsan_close_with_tag") == 0) return (void *)t_fdsan_close_with_tag;
  }

  return dlsym(handle, name);
}

static void *t_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
  if (no_hinted_mmap && addr && !(flags & MAP_FIXED)) {
    printf("a backup page was reserved at a hint under an unlimited stack limit\n");
    fflush(stdout);

    _exit(1);
  }
  if (fail_fixed_mmap && (flags & MAP_FIXED)) {
    errno = ENOMEM;

    return MAP_FAILED;
  }
  if (misplace_hinted_mmap && addr && !(flags & MAP_FIXED)) {
    misplace_hinted_mmap = false;
    void *p = mmap(NULL, len, prot, flags, fd, off);
    if (p != MAP_FAILED) misplaced_at = (uintptr_t)p;

    return p;
  }

  return mmap(addr, len, prot, flags, fd, off);
}

static void *t_mremap(void *old, size_t old_len, size_t new_len, int flags, void *new_addr) {
  if (++mremap_calls == fail_mremap_call) {
    errno = ENOMEM;

    return MAP_FAILED;
  }

  return mremap(old, old_len, new_len, flags, new_addr);
}

static void *t_realloc(void *p, size_t size) {
  if (!fail_realloc) return realloc(p, size);

  errno = ENOMEM;

  return NULL;
}

/* fork() of the test's own children (hook.c above keeps the real one): a failed fork is a
   fixture error, never a child that "exited 0" (waitpid(-1) leaves the status untouched) */
static pid_t t_fork(void) {
  pid_t pid = fork();
  if (pid == -1) {
    printf("fixture: fork failed: %s\n", strerror(errno));

    _exit(2);
  }

  return pid;
}
#define fork() t_fork()

/* a hook left in stale memory: reaching it ends the process */
static void stale_hook(void *impl, const void *args) { (void)impl; (void)args; _exit(3); }

/* a block the size of a module table is filled like a freed table of
   registered API v5 modules (the stale bytes a reused block can hold) */
static void *t_malloc(size_t size) {
  void *p = malloc(size);
  if (p && poison_malloc && size > 0 && size % sizeof(struct rezygisk_module) == 0) {
    for (struct rezygisk_module *m = p; (char *)m < (char *)p + size; m++) {
      memset(m, 0x5a, sizeof(*m));
      m->abi.api_version = 5;
      m->abi.pre_app_specialize = (void *)stale_hook;
      m->abi.post_app_specialize = (void *)stale_hook;
    }
  }

  return p;
}

/* link stand-ins for what the tested functions do not reach */
void free_maps(struct maps_info *maps) { (void)maps; }
/* PLTI stand-ins: a hook succeeds only in a library added before, the
   way plti_add_hook only finds libraries in its list; an added library
   must start with an ELF header in this process */
static char plti_known[64][PATH_MAX];
static int plti_known_count = 0;
static int plti_not_elf = 0;

/* PLTI model (plti_model set): the context keeps its hook table the way
   plti.c does, and a remove behaves like plti_internal_remove_hook
   (plti.c:470-499): each matching slot is restored and its names freed in
   turn; when model_fail names the symbol, the restore of its last matching
   slot fails after the earlier ones were freed, and the table is left as it
   was. A freed name is only recorded, so a later read of it (the compare
   of every remove) or a second free (plti_deinit) is counted instead of
   reaching the allocator. */
static bool plti_model = false;
static const char *model_fail = NULL;
static int model_fail_times = 0;
static const void *model_freed[64];
static int model_freed_count = 0, model_stale_reads = 0, model_double_frees = 0, model_deinits = 0;
/* hooks still in the table when PLTI is released (plti_deinit) */
static size_t model_left_at_deinit = 0;
static char model_removed[16][64];
static int model_removed_count = 0;

static bool model_is_freed(const void *p) {
  for (int i = 0; i < model_freed_count; i++) if (model_freed[i] == p) return true;

  return false;
}

static void model_free(const void *p) {
  if (model_is_freed(p)) model_double_frees++;
  else if (model_freed_count < 64) model_freed[model_freed_count++] = p;
}

/* the original target PLTI saved for each hooked symbol, one distinct
   value per symbol; a test that stands in its own original updates it */
static char model_tokens[16];
static char model_orig_name[16][64];
static const void *model_orig[16];
static int model_orig_count = 0;

static int model_orig_index(const char *n) {
  for (int i = 0; i < model_orig_count; i++) if (strcmp(model_orig_name[i], n) == 0) return i;
  if (model_orig_count == 16) _exit(2);

  snprintf(model_orig_name[model_orig_count], 64, "%s", n);
  model_orig[model_orig_count] = &model_tokens[model_orig_count];

  return model_orig_count++;
}

static void model_expect(const char *n, const void *original) {
  model_orig[model_orig_index(n)] = original;
}

static void model_add(struct plti *c, const char *l, const char *n) {
  c->hooks = realloc(c->hooks, (c->hook_count + 1) * sizeof(*c->hooks));
  c->hooks[c->hook_count].lib_name = strdup(l);
  c->hooks[c->hook_count].name = strdup(n);
  c->hooks[c->hook_count].address = (void *)(uintptr_t)(c->hook_count + 1);
  c->hook_count++;
}

static bool model_remove(struct plti *c, const char *l, const char *n, void **o) {
  /* PLTI refuses a remove without a saved original before it reads its table (plti.c:552-569) */
  if (!o || *o == NULL) return false;

  bool match[64] = { false };
  size_t matching = 0;
  for (size_t i = 0; i < c->hook_count && i < 64; i++) {
    if (model_is_freed(c->hooks[i].lib_name) || model_is_freed(c->hooks[i].name)) { model_stale_reads++; continue; }
    if (strcmp(c->hooks[i].lib_name, l) != 0 || strcmp(c->hooks[i].name, n) != 0) continue;

    match[i] = true;
    matching++;
  }
  if (matching == 0) return false;

  /* PLTI writes the given original back into each slot: another symbol's
     original would leave the GOT calling the wrong function */
  if (*o != model_orig[model_orig_index(n)]) {
    printf("%s restored with another original\n", n);

    _exit(5);
  }

  bool fail = model_fail && strcmp(model_fail, n) == 0 && model_fail_times > 0;
  if (fail) model_fail_times--;

  size_t seen = 0;
  for (size_t i = 0; i < c->hook_count && i < 64; i++) {
    if (!match[i]) continue;
    if (fail && ++seen == matching) return false;

    model_free(c->hooks[i].lib_name);
    model_free(c->hooks[i].name);
  }

  size_t kept = 0;
  for (size_t i = 0; i < c->hook_count && i < 64; i++) if (!match[i]) c->hooks[kept++] = c->hooks[i];
  c->hook_count = kept;
  if (model_removed_count < 16) snprintf(model_removed[model_removed_count++], 64, "%s", n);

  return true;
}

/* a library the model hooks in: a symbol named in model_absent has no PLT
   slot there, so its hook fails like plti_internal_add_hook (plti.c:324-328)
   before any backup is written */
static const char *model_absent[4];

/* the backup gets the symbol's original target when still NULL
   (plti.c:339-341); a remove only reads it (plti.c:552-569), so it
   stays set */
static void model_backup(const char *n, void **b) {
  int k = model_orig_index(n);
  if (b && *b == NULL) *b = (void *)model_orig[k];
}

/* a hook PLTI accepts: its slot is added and its backup written */
static void model_hook(struct plti *c, const char *l, const char *n, void **b) {
  model_add(c, l, n);
  model_backup(n, b);
}

static bool model_has(const char *n) {
  for (size_t i = 0; i < sizeof(model_absent) / sizeof(*model_absent); i++)
    if (model_absent[i] && strcmp(model_absent[i], n) == 0) return false;

  return true;
}

static bool model_was_removed(const char *n) {
  for (int i = 0; i < model_removed_count; i++) if (strcmp(model_removed[i], n) == 0) return true;

  return false;
}

static void model_reset(void) {
  plti_model = true;
  memset(&plti_ctx, 0, sizeof(plti_ctx));
  model_fail = NULL;
  model_fail_times = 0;
  memset(model_absent, 0, sizeof(model_absent));
  model_freed_count = model_stale_reads = model_double_frees = model_deinits = model_removed_count = model_orig_count = 0;
  model_left_at_deinit = 0;
}

bool plti_add_hook(struct plti *c, const char *l, const char *n, void *cb, void **b) {
  (void)cb;
  if (plti_model) {
    if (!model_has(n)) return false;

    model_hook(c, l, n, b);

    return true;
  }
  for (int i = 0; i < plti_known_count; i++) if (strcmp(plti_known[i], l) == 0) return true;

  return false;
}
bool plti_deinit(struct plti *c) {
  if (!plti_model) return true;

  model_deinits++;
  model_left_at_deinit = c->hook_count;
  for (size_t i = 0; i < c->hook_count; i++) {
    model_free(c->hooks[i].lib_name);
    model_free(c->hooks[i].name);
  }
  c->hooks = NULL;
  c->hook_count = 0;

  return true;
}
bool plti_add_lib(struct plti *c, const char *l) { (void)c; (void)l; return plti_model; }
int parse_int(const char *s) { return atoi(s); }
bool rezygiskd_update_mns(enum mount_namespace_state s, char *b, size_t n) { (void)s; (void)b; (void)n; return false; }
static int flags_requests = 0;
uint32_t rezygiskd_get_process_flags(uid_t u, const char *const p) { (void)u; (void)p; flags_requests++; return 0; }
/* the zygiskd index of the last companion and module dir request */
static size_t companion_index = SIZE_MAX, module_dir_index = SIZE_MAX;
int rezygiskd_get_module_dir(size_t i) { module_dir_index = i; return -1; }
int rezygiskd_connect_companion(size_t i) { companion_index = i; return -1; }
/* the path of every FileDescriptorInfo: "" is a file that is gone */
static const char *std_string = "";
const char *read_std_string(const void *p) { (void)p; return std_string; }
bool plti_remove_hook_by_prefix(struct plti *c, const char *l, const char *n, void **o) { return plti_model && model_remove(c, l, n, o); }
bool plti_remove_hook(struct plti *c, const char *l, const char *n, void **o) { return plti_model && model_remove(c, l, n, o); }
bool plti_init(struct plti *c) { (void)c; return false; }
bool plti_add_manual_lib(struct plti *c, const char *p, uintptr_t b) {
  (void)c;
  if (b == 0 || memcmp((const void *)b, "\177ELF", 4) != 0) { plti_not_elf++; return false; }
  if (plti_known_count < 64) snprintf(plti_known[plti_known_count++], PATH_MAX, "%s", p);

  return true;
}
bool plti_add_hook_by_prefix(struct plti *c, const char *l, const char *n, void *cb, void **b) {
  (void)cb;
  if (!plti_model || !model_has(n)) return false;

  model_hook(c, l, n, b);

  return true;
}
void csoloader_deinit(void) {}
bool csoloader_abandon(struct csoloader *lib) { (void)lib; return true; }

/* ---- module loading (F4): three modules, the first two fail to load ---- */
static char module_paths[3][PATH_MAX];
static size_t removed[8];
static int removed_count = 0;
static int module_reads = 0;

bool rezygiskd_read_modules(struct zygisk_modules *modules) {
  module_reads++;
  modules->modules_count = 3;
  modules->modules = malloc(3 * sizeof(char *));
  for (int i = 0; i < 3; i++) modules->modules[i] = strdup(module_paths[i]);

  return true;
}

void free_modules(struct zygisk_modules *modules) {
  for (size_t i = 0; i < modules->modules_count; i++) free(modules->modules[i]);
  free(modules->modules);
}

static struct csoloader_elf test_img = { .elf = "test.so" };
bool csoloader_load(struct csoloader *lib, const char *lib_path) { lib->img = &test_img; return strstr(lib_path, "broken") == NULL; }
bool csoloader_unload(struct csoloader *lib) { (void)lib; return true; }
static void fake_entry(void *a, void *b) { (void)a; (void)b; }
void *csoloader_get_symbol(struct csoloader *lib, const char *name) { (void)lib; (void)name; return (void *)fake_entry; }

/* the daemon closes the gap after each removal, like zygiskd.c does; the removal with the
   number fail_removal_at fails (the daemon keeps that module) */
static int fail_removal_at = -1;
bool rezygiskd_remove_module(size_t index) {
  removed[removed_count++] = index;

  return removed_count - 1 != fail_removal_at;
}

static int test_remove_failed_modules(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  mkdir(dir, 0700);

  const char *names[3] = { "broken_a.so", "broken_b.so", "working.so" };
  for (int i = 0; i < 3; i++) {
    snprintf(module_paths[i], PATH_MAX, "%s/%s", dir, names[i]);
    FILE *f = fopen(module_paths[i], "w");
    if (f == NULL) return 2;
    fclose(f);
  }

  if (!load_modules_only()) return 2;

  /* daemon list [a, b, w]: removing a leaves [b, w], so b is index 0 too */
  if (removed_count == 2 && removed[0] == 0 && removed[1] == 0 && zygisk_module_length == 1) return 0;

  printf("removed %d module(s): indices", removed_count);
  for (int i = 0; i < removed_count; i++) printf(" %zu", removed[i]);
  printf(", %zu loaded\n", zygisk_module_length);

  return 1;
}

/* ---- a failed removal: zygiskd keeps [a, b, w] after a, then [a, w] after b, so the loaded
   module w (loader slot 0) is zygiskd's module 1 for its companion and module dir; an id
   outside the loaded modules reaches neither request ---- */
static int test_companion_index_after_failed_removal(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  mkdir(dir, 0700);

  const char *names[3] = { "broken_a.so", "broken_b.so", "working.so" };
  for (int i = 0; i < 3; i++) {
    snprintf(module_paths[i], PATH_MAX, "%s/%s", dir, names[i]);
    FILE *f = fopen(module_paths[i], "w");
    if (f == NULL) return 2;
    fclose(f);
  }

  fail_removal_at = 0;
  if (!load_modules_only() || zygisk_module_length != 1) return 2;

  struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  g_ctx = &ctx;
  api_connect_companion(zygisk_modules[0].api.impl);
  api_get_module_dir(zygisk_modules[0].api.impl);
  size_t first_companion = companion_index, first_dir = module_dir_index;

  companion_index = module_dir_index = SIZE_MAX;
  api_connect_companion(ENCODE_ID((void *)1));
  api_get_module_dir(ENCODE_ID((void *)1));
  g_ctx = NULL;

  if (first_companion == 1 && first_dir == 1 && companion_index == SIZE_MAX && module_dir_index == SIZE_MAX) return 0;

  printf("companion index %zu, module dir index %zu (want 1, 1); out-of-range id: %zu, %zu\n", first_companion, first_dir, companion_index, module_dir_index);

  return 1;
}

/* ---- a module whose entry never registers: its pre/post specialize
   hooks are absent, not whatever was left in the module table ---- */
static int test_unregistered_module_skipped(void) {
  const char *dir = getenv("TEST_DIR");
  if (dir == NULL) return 2;
  mkdir(dir, 0700);

  const char *names[3] = { "broken_a.so", "broken_b.so", "working.so" };
  for (int i = 0; i < 3; i++) {
    snprintf(module_paths[i], PATH_MAX, "%s/%s", dir, names[i]);
    FILE *f = fopen(module_paths[i], "w");
    if (f == NULL) return 2;
    fclose(f);
  }

  poison_malloc = true;
  bool loaded = load_modules_only();
  poison_malloc = false;
  if (!loaded || zygisk_module_length != 1) return 2;

  /* in a child: calling a stale function pointer crashes it */
  pid_t pid = fork();
  if (pid == 0) {
    struct app_specialize_args_v5 args;
    memset(&args, 0, sizeof(args));
    struct zygisk_context ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.args.app = &args;
    FLAG_SET(&ctx, APP_SPECIALIZE);

    rz_run_modules_pre(&ctx);
    rz_run_modules_post(&ctx);

    _exit(0);
  }

  int status = 0;
  waitpid(pid, &status, 0);
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;

  printf("specializing with an unregistered module ended the process: status 0x%x\n", status);

  return 1;
}

/* ---- an isolated service without an app data dir (null jstring) ---- */
/* ART aborts the process when GetStringUTFChars gets a null string */
static const char *t_get_string_utf_chars(JNIEnv *env, jstring s, jboolean *copy) {
  (void)env; (void)copy;
  if (s == NULL) _exit(4);

  return "/data/user/0/com.example.app";
}
static void t_release_string_utf_chars(JNIEnv *env, jstring s, const char *c) { (void)env; (void)s; (void)c; }

static int test_isolated_without_data_dir(void) {
  pid_t pid = fork();
  if (pid == 0) {
    struct JNINativeInterface table;
    memset(&table, 0, sizeof(table));
    table.GetStringUTFChars = t_get_string_utf_chars;
    table.ReleaseStringUTFChars = t_release_string_utf_chars;
    JNIEnv env = &table;

    jint uid = 99000;
    jstring data_dir = NULL;
    struct app_specialize_args_v5 args;
    memset(&args, 0, sizeof(args));
    args.uid = &uid;
    args.app_data_dir = &data_dir;

    struct zygisk_context ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.env = &env;
    ctx.args.app = &args;
    ctx.process = "com.example.app:isolated";

    rz_app_specialize_pre(&ctx);

    /* the process is still specialized: its flags were asked for */
    _exit(flags_requests == 1 ? 0 : 5);
  }

  int status = 0;
  waitpid(pid, &status, 0);
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;

  printf("isolated service without a data dir: status 0x%x (0x400: null string read, 0x500: no flags request)\n", status);

  return 1;
}

/* ---- the process name taken before an app fork is released once in
   zygote too ---- */
static int utf_gets = 0, utf_releases = 0;
static const char *t_counting_get(JNIEnv *env, jstring s, jboolean *copy) { (void)env; (void)s; (void)copy; utf_gets++; return "com.example.app"; }
static void t_counting_release(JNIEnv *env, jstring s, const char *c) { (void)env; (void)s; (void)c; utf_releases++; }
static int t_fork_parent(void) { return 12345; }

static int test_fork_parent_releases_name(void) {
  struct JNINativeInterface table;
  memset(&table, 0, sizeof(table));
  table.GetStringUTFChars = t_counting_get;
  table.ReleaseStringUTFChars = t_counting_release;
  JNIEnv env = &table;

  jint uid = 10123;
  jstring nice_name = (jstring)&uid;
  struct app_specialize_args_v5 args;
  memset(&args, 0, sizeof(args));
  args.uid = &uid;
  args.nice_name = &nice_name;

  old_fork = t_fork_parent;

  struct zygisk_context ctx;
  rz_init(&ctx, &env, &args);
  rz_nativeForkAndSpecialize_pre(&ctx);
  rz_nativeForkAndSpecialize_post(&ctx);
  rz_cleanup(&ctx);

  if (utf_gets == 1 && utf_releases == 1) return 0;

  printf("zygote side of an app fork: %d GetStringUTFChars, %d ReleaseStringUTFChars\n", utf_gets, utf_releases);

  return 1;
}

/* ---- the forkAndSpecialize forms with two booleans after the app data dir
   (AOSP Zygote.java android16-qpr2-release, android17-release: samsung_b;
   android17-qpr2-release, with cgroupUid after uid: c) declare them as
   "boolean isTopApp, boolean useFifoUi": the module's is_top_app is the
   first of the two ---- */
static int top_app_seen = -1;
static jint t_orig_records_top_app(JNIEnv *env, jclass clazz, ...) {
  (void)env; (void)clazz;
  top_app_seen = g_ctx ? *g_ctx->args.app->is_top_app : -2;

  return 0;
}

static int test_top_app_before_fifo_ui(void) {
  struct JNINativeInterface table;
  memset(&table, 0, sizeof(table));
  table.GetStringUTFChars = t_counting_get;
  table.ReleaseStringUTFChars = t_counting_release;
  JNIEnv env = &table;
  jstring s = (jstring)&table;
  old_fork = t_fork_parent;
  nativeForkAndSpecialize_orig = (void *)t_orig_records_top_app;
  int bad = 0;

  top_app_seen = -1;
  nativeForkAndSpecialize_samsung_b(&env, NULL, 10123, 10123, NULL, 0, NULL, 0, s, s, NULL, NULL, JNI_FALSE, s, s,
    JNI_TRUE, JNI_FALSE, NULL, NULL, JNI_FALSE, JNI_FALSE, JNI_FALSE);
  if (top_app_seen != JNI_TRUE) { printf("android 16 qpr2 form: is_top_app read %d, want %d\n", top_app_seen, JNI_TRUE); bad = 1; }

  top_app_seen = -1;
  nativeForkAndSpecialize_c(&env, NULL, 10123, 10123, 10123, NULL, 0, NULL, 0, s, s, NULL, NULL, JNI_FALSE, s, s,
    JNI_TRUE, JNI_FALSE, NULL, NULL, JNI_FALSE, JNI_FALSE, JNI_FALSE);
  if (top_app_seen != JNI_TRUE) { printf("android 17 form: is_top_app read %d, want %d\n", top_app_seen, JNI_TRUE); bad = 1; }

  return bad;
}

/* ---- a fork that fails in nativeForkAndSpecialize/nativeForkSystemServer:
   zygote stays zygote, the native fork gets the failure ---- */
static int fork_calls = 0;
static int t_fork_fails(void) { fork_calls++; errno = EAGAIN; return -1; }
static int entry_calls = 0;
static void counting_entry(void *api, void *env) { (void)api; (void)env; entry_calls++; }

static bool sigchld_blocked(void) {
  sigset_t set;
  sigprocmask(SIG_BLOCK, NULL, &set);

  return sigismember(&set, SIGCHLD) == 1;
}

/* exit codes: 0 ok, 1 forked twice, 2 wrong fork result, 3 ran as child,
   4 name not paired, 5 zygisk would unmap, 6 SIGCHLD left blocked */
static int fork_failure_case(bool server) {
  struct JNINativeInterface table;
  memset(&table, 0, sizeof(table));
  table.GetStringUTFChars = t_counting_get;
  table.ReleaseStringUTFChars = t_counting_release;
  JNIEnv env = &table;

  jint uid = 10123;
  jstring nice_name = (jstring)&uid;
  jstring data_dir = NULL;
  struct app_specialize_args_v5 app;
  memset(&app, 0, sizeof(app));
  app.uid = &uid;
  app.nice_name = &nice_name;
  app.app_data_dir = &data_dir;
  struct server_specialize_args_v1 srv;
  memset(&srv, 0, sizeof(srv));
  srv.uid = &uid;

  /* one loaded module: its entry runs only when modules are run */
  zygisk_modules = calloc(1, sizeof(struct rezygisk_module));
  zygisk_modules[0].zygisk_module_entry = counting_entry;
  zygisk_modules[0].lib.img = &test_img;
  zygisk_module_length = 1;

  old_fork = t_fork_fails;

  struct zygisk_context ctx;
  rz_init(&ctx, &env, server ? (void *)&srv : (void *)&app);
  if (server) rz_nativeForkSystemServer_pre(&ctx);
  else rz_nativeForkAndSpecialize_pre(&ctx);

  /* the original native's fork() */
  errno = 0;
  int ret = new_fork();
  int ret_errno = errno;

  if (server) rz_nativeForkSystemServer_post(&ctx);
  else rz_nativeForkAndSpecialize_post(&ctx);
  rz_cleanup(&ctx);

  printf("fork calls %d, native fork %d errno %d, flags requests %d, module entries %d, name %d/%d, unmap %d, SIGCHLD blocked %d\n",
         fork_calls, ret, ret_errno, flags_requests, entry_calls, utf_gets, utf_releases, should_unmap_zygisk, sigchld_blocked());

  if (fork_calls != 1) return 1;
  if (ret != -1 || ret_errno != EAGAIN) return 2;
  if (flags_requests != 0 || entry_calls != 0) return 3;
  if (!server && (utf_gets != 1 || utf_releases != 1)) return 4;
  if (should_unmap_zygisk) return 5;
  if (sigchld_blocked()) return 6;

  return 0;
}

static int test_fork_fails(bool server) {
  pid_t pid = fork();
  if (pid == 0) _exit(fork_failure_case(server));

  int status = 0;
  waitpid(pid, &status, 0);
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;

  printf("failed %s fork: status 0x%x\n", server ? "system_server" : "app", status);

  return 1;
}

/* specializing in place (no fork) is still the child: flags are asked for */
static int test_specialize_in_place(void) {
  pid_t pid = fork();
  if (pid == 0) {
    struct JNINativeInterface table;
    memset(&table, 0, sizeof(table));
    table.GetStringUTFChars = t_counting_get;
    table.ReleaseStringUTFChars = t_counting_release;
    JNIEnv env = &table;

    jint uid = 10123;
    jstring nice_name = (jstring)&uid;
    jstring data_dir = NULL;
    struct app_specialize_args_v5 app;
    memset(&app, 0, sizeof(app));
    app.uid = &uid;
    app.nice_name = &nice_name;
    app.app_data_dir = &data_dir;

    struct zygisk_context ctx;
    rz_init(&ctx, &env, &app);
    rz_nativeSpecializeAppProcess_pre(&ctx);

    _exit(flags_requests == 1 ? 0 : 1);
  }

  int status = 0;
  waitpid(pid, &status, 0);
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;

  printf("specialize in place: status 0x%x\n", status);

  return 1;
}

/* ---- JNI hooks (R15 :432): more methods than the 32-entry table ---- */
#define NMETHODS 33
static void *orig_fns[NMETHODS];
static void *art_methods[NMETHODS][1];
static int registered = -1;

static jclass f_FindClass(JNIEnv *e, const char *n) { (void)e; (void)n; return (jclass)1; }
static jmethodID f_GetMethodID(JNIEnv *e, jclass c, const char *n, const char *s) { (void)e; (void)c; (void)s; return (jmethodID)(uintptr_t)(atoi(n + 1) + 1); }
static jmethodID f_GetStaticMethodID(JNIEnv *e, jclass c, const char *n, const char *s) { (void)e; (void)c; (void)n; (void)s; return NULL; }
static jobject f_ToReflectedMethod(JNIEnv *e, jclass c, jmethodID m, jboolean st) { (void)e; (void)c; (void)st; return (jobject)m; }
static jint f_CallIntMethod(JNIEnv *e, jobject o, jmethodID m, ...) { (void)e; (void)o; (void)m; return 0x100; }
static jboolean f_ExceptionCheck(JNIEnv *e) { (void)e; return 0; }
static void f_ExceptionClear(JNIEnv *e) { (void)e; }
static void f_DeleteLocalRef(JNIEnv *e, jobject o) { (void)e; (void)o; }
static jlong f_GetLongField(JNIEnv *e, jobject o, jfieldID f) { (void)e; (void)f; return (jlong)(uintptr_t)art_methods[(uintptr_t)o - 1]; }
static jint f_RegisterNatives(JNIEnv *e, jclass c, const JNINativeMethod *m, jint n) { (void)e; (void)c; (void)m; registered = n; return 0; }

static int test_jni_table_full(void) {
  struct JNINativeInterface table = {
    .FindClass = f_FindClass, .GetMethodID = f_GetMethodID, .GetStaticMethodID = f_GetStaticMethodID,
    .ToReflectedMethod = f_ToReflectedMethod, .CallIntMethod = f_CallIntMethod, .ExceptionCheck = f_ExceptionCheck,
    .ExceptionClear = f_ExceptionClear, .DeleteLocalRef = f_DeleteLocalRef, .GetLongField = f_GetLongField,
    .RegisterNatives = f_RegisterNatives
  };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;

  can_hook_jni = true;
  MODIFIER_NATIVE = 0x100;
  art_method_field = (jfieldID)1;
  data_offset = 0;

  static char names[NMETHODS][8];
  JNINativeMethod methods[NMETHODS];
  for (int i = 0; i < NMETHODS; i++) {
    orig_fns[i] = (void *)(uintptr_t)(0x1000 + i);
    art_methods[i][0] = orig_fns[i];
    snprintf(names[i], sizeof(names[i]), "m%d", i);
    methods[i] = (JNINativeMethod){ .name = names[i], .signature = "()V", .fnPtr = (void *)(uintptr_t)(0x9000 + i) };
  }

  hook_jni_methods(env, "com/example/Target", methods, NMETHODS);

  /* the first 32 are hooked (backup = original), the 33rd could not be */
  for (int i = 0; i < 32; i++) {
    if (methods[i].fnPtr != orig_fns[i]) { printf("method %d not hooked\n", i); return 1; }
  }
  if (registered == 32 && methods[32].fnPtr == NULL) return 0;

  printf("registered %d; method 33 reports %p (NULL = not hooked)\n", registered, methods[32].fnPtr);

  return 1;
}

/* ---- JNI hooks: the ArtMethod page is the clean page again after cleanup ----
   Hooking writes the method's entry slot. Since the ART page fix (stash_art_page,
   sync_art_pages, the remap in rz_cleanup) that write lands on a copy, and cleanup
   maps the untouched page back: an app sees its own clean page, not an anonymous
   copy left by a write. The ArtMethod here sits in a MAP_PRIVATE page of a memfd,
   like ART's methods in a file mapping; /proc/self/pagemap bit 61 tells the shared
   page (1) from a private copy (0), bit 63 that the page is present. */
static uintptr_t *art_slot;

static jmethodID jp_GetMethodID(JNIEnv *e, jclass c, const char *n, const char *s) {
  (void)e; (void)c;

  return strcmp(n, nativeForkAndSpecialize_methods[0].name) == 0 && strcmp(s, nativeForkAndSpecialize_methods[0].signature) == 0 ? (jmethodID)1 : NULL;
}
static jlong jp_GetLongField(JNIEnv *e, jobject o, jfieldID f) { (void)e; (void)o; (void)f; return (jlong)(uintptr_t)art_slot; }
/* like ART: RegisterNatives writes the new entry into the ArtMethod */
static jint jp_RegisterNatives(JNIEnv *e, jclass c, const JNINativeMethod *m, jint n) {
  (void)e; (void)c;
  for (jint i = 0; i < n; i++) {
    if (strcmp(m[i].name, nativeForkAndSpecialize_methods[0].name) == 0 && strcmp(m[i].signature, nativeForkAndSpecialize_methods[0].signature) == 0) *art_slot = (uintptr_t)m[i].fnPtr;
  }

  return 0;
}

/* pagemap entry of the page holding addr; 0 when it cannot be read */
static uint64_t pagemap_entry(const void *addr) {
  int fd = open("/proc/self/pagemap", O_RDONLY);
  if (fd == -1) return 0;

  uint64_t entry = 0;
  long page = sysconf(_SC_PAGESIZE);
  if (pread(fd, &entry, sizeof(entry), (off_t)((uintptr_t)addr / (uintptr_t)page * sizeof(entry))) != (ssize_t)sizeof(entry)) entry = 0;
  close(fd);

  return entry;
}

static int test_jni_hook_page_restored(void) {
  /* stash_art_page skips every page under an unlimited stack limit: use a finite one */
  struct rlimit stack;
  if (getrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  if (stack.rlim_cur == RLIM_INFINITY) {
    stack.rlim_cur = stack.rlim_max == RLIM_INFINITY || stack.rlim_max > 8 << 20 ? 8 << 20 : stack.rlim_max;
    if (setrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  }

  long page = sysconf(_SC_PAGESIZE);
  const uintptr_t orig = 0x1234;
  int fd = memfd_create("artmethod", 0);
  if (fd == -1 || ftruncate(fd, page) == -1 || pwrite(fd, &orig, sizeof(orig), 0) != (ssize_t)sizeof(orig)) return 2;
  art_slot = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
  close(fd);
  if (art_slot == MAP_FAILED) return 2;

  /* control: read, the page is present and shared, as the measurement needs */
  volatile uintptr_t before = *art_slot;
  uint64_t entry = pagemap_entry(art_slot);
  if (before != orig || !(entry >> 63 & 1) || !(entry >> 61 & 1)) {
    printf("fixture: page before hooking present %d shared %d\n", (int)(entry >> 63 & 1), (int)(entry >> 61 & 1));

    return 2;
  }

  struct JNINativeInterface table = {
    .FindClass = f_FindClass, .GetMethodID = jp_GetMethodID, .GetStaticMethodID = f_GetStaticMethodID,
    .ToReflectedMethod = f_ToReflectedMethod, .CallIntMethod = f_CallIntMethod, .ExceptionCheck = f_ExceptionCheck,
    .ExceptionClear = f_ExceptionClear, .DeleteLocalRef = f_DeleteLocalRef, .GetLongField = jp_GetLongField,
    .RegisterNatives = jp_RegisterNatives
  };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;
  can_hook_jni = true;
  MODIFIER_NATIVE = 0x100;
  art_method_field = (jfieldID)1;
  data_offset = 0;

  do_hook_zygote(env);
  if (*art_slot == orig || nativeForkAndSpecialize_orig != (void *)orig) {
    printf("nativeForkAndSpecialize not hooked: slot %#lx, backup %p\n", (unsigned long)*art_slot, nativeForkAndSpecialize_orig);

    return 1;
  }

  struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.env = env;
  ctx.pid = 0;
  rz_cleanup(&ctx);

  /* the slot first: reading it faults the page in */
  uintptr_t after = *art_slot;
  entry = pagemap_entry(art_slot);
  if (!(entry >> 63 & 1)) return 2;
  if (after == orig && (entry >> 61 & 1)) return 0;

  printf("after cleanup: slot %#lx (original %#lx), page shared %d (0: a private copy left by the hook)\n", (unsigned long)after, (unsigned long)orig, (int)(entry >> 61 & 1));

  return 1;
}

/* ---- JNI hooks on an ArtMethod page that could not be stashed ----
   With no backup address (unlimited stack limit) or no memory for the list, the hook goes into
   the ART page itself, and remapping stashed pages in rz_cleanup does not undo it. libzygisk.so
   is unmapped after cleanup, so ReZygisk's own hooks get their original entry back (or, when one
   could not be recorded, libzygisk.so stays mapped); a module's hook stays, as on a stashed page.
   Two methods share the page here: nativeForkAndSpecialize in art_slot[0] and, for the "later
   stashed" case, nativeSpecializeAppProcess in art_slot[1], whose lookup lowers the stack limit
   so that its stash, of the page already holding the first hook, succeeds. */
enum unstashed_kind { UNSTASHED_ZYGOTE, UNSTASHED_MODULE, UNSTASHED_UNTRACKED, UNSTASHED_LATER_STASHED };
static bool answer_second = false;

static jmethodID ju_GetMethodID(JNIEnv *e, jclass c, const char *n, const char *s) {
  (void)e; (void)c;
  if (strcmp(n, nativeForkAndSpecialize_methods[0].name) == 0 && strcmp(s, nativeForkAndSpecialize_methods[0].signature) == 0) return (jmethodID)1;
  if (!answer_second || strcmp(n, nativeSpecializeAppProcess_methods[0].name) != 0 || strcmp(s, nativeSpecializeAppProcess_methods[0].signature) != 0) return NULL;

  struct rlimit stack;
  if (getrlimit(RLIMIT_STACK, &stack) == 0) {
    stack.rlim_cur = 8 << 20;
    setrlimit(RLIMIT_STACK, &stack);
  }

  return (jmethodID)2;
}
static jlong ju_GetLongField(JNIEnv *e, jobject o, jfieldID f) { (void)e; (void)f; return (jlong)(uintptr_t)&art_slot[(uintptr_t)o == 2]; }
static jint ju_RegisterNatives(JNIEnv *e, jclass c, const JNINativeMethod *m, jint n) {
  (void)e; (void)c;
  for (jint i = 0; i < n; i++) {
    if (strcmp(m[i].name, nativeForkAndSpecialize_methods[0].name) == 0) art_slot[0] = (uintptr_t)m[i].fnPtr;
    if (strcmp(m[i].name, nativeSpecializeAppProcess_methods[0].name) == 0) art_slot[1] = (uintptr_t)m[i].fnPtr;
  }

  return 0;
}

static int jni_unstashed_case(enum unstashed_kind kind) {
  struct rlimit stack;
  if (getrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  stack.rlim_cur = RLIM_INFINITY;
  if (kind != UNSTASHED_UNTRACKED && (stack.rlim_max != RLIM_INFINITY || setrlimit(RLIMIT_STACK, &stack) == -1)) {
    printf("fixture: the stack limit cannot be made unlimited\n");

    return 2;
  }

  long page = sysconf(_SC_PAGESIZE);
  const uintptr_t orig = 0x1234, orig2 = 0x2345, module_hook = 0x5678;
  art_slot = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (art_slot == MAP_FAILED) return 2;
  art_slot[0] = orig;
  art_slot[1] = orig2;

  struct JNINativeInterface table = {
    .FindClass = f_FindClass, .GetMethodID = ju_GetMethodID, .GetStaticMethodID = f_GetStaticMethodID,
    .ToReflectedMethod = f_ToReflectedMethod, .CallIntMethod = f_CallIntMethod, .ExceptionCheck = f_ExceptionCheck,
    .ExceptionClear = f_ExceptionClear, .DeleteLocalRef = f_DeleteLocalRef, .GetLongField = ju_GetLongField,
    .RegisterNatives = ju_RegisterNatives
  };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;
  can_hook_jni = true;
  MODIFIER_NATIVE = 0x100;
  art_method_field = (jfieldID)1;
  data_offset = 0;
  answer_second = kind == UNSTASHED_LATER_STASHED;

  if (kind == UNSTASHED_MODULE) {
    /* a module hooking the method through the API (hook_jni_native_methods) */
    JNINativeMethod m = { nativeForkAndSpecialize_methods[0].name, nativeForkAndSpecialize_methods[0].signature, (void *)module_hook };
    hook_jni_methods(env, "com/android/internal/os/Zygote", &m, 1);
    if (art_slot[0] != module_hook || m.fnPtr != (void *)orig) {
      printf("module hook not placed: slot %#lx, backup %p\n", (unsigned long)art_slot[0], m.fnPtr);

      return 1;
    }
  } else {
    fail_realloc = kind == UNSTASHED_UNTRACKED;
    no_hinted_mmap = kind == UNSTASHED_ZYGOTE;
    do_hook_zygote(env);
    fail_realloc = no_hinted_mmap = false;
    if (art_slot[0] == orig || nativeForkAndSpecialize_orig != (void *)orig) {
      printf("nativeForkAndSpecialize not hooked: slot %#lx, backup %p\n", (unsigned long)art_slot[0], nativeForkAndSpecialize_orig);

      return 1;
    }
  }
  /* only the later stashed case stashes the page (on the second method) */
  if (jni_hook_list_count != (kind == UNSTASHED_LATER_STASHED ? 1u : 0u)) {
    printf("fixture: %zu pages stashed\n", jni_hook_list_count);

    return 2;
  }

  struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.env = env;
  ctx.pid = 0;
  enable_unloader = false;
  rz_cleanup(&ctx);
  if (!enable_unloader) {
    printf("rz_cleanup did not run to its end\n");

    return 2;
  }

  switch (kind) {
    case UNSTASHED_ZYGOTE: if (art_slot[0] == orig && should_unmap_zygisk) return 0; break;
    case UNSTASHED_MODULE: if (art_slot[0] == module_hook && should_unmap_zygisk) return 0; break;
    /* the hook stays, so libzygisk.so must stay mapped */
    case UNSTASHED_UNTRACKED: if (art_slot[0] != orig && !should_unmap_zygisk) return 0; break;
    case UNSTASHED_LATER_STASHED: if (art_slot[0] == orig && art_slot[1] == orig2 && should_unmap_zygisk) return 0; break;
  }

  printf("after cleanup: slots %#lx %#lx (original %#lx %#lx), unmap libzygisk.so %d\n", (unsigned long)art_slot[0], (unsigned long)art_slot[1],
         (unsigned long)orig, (unsigned long)orig2, (int)should_unmap_zygisk);

  return 1;
}

/* ---- ART page sync: one stash per page, other writers' words, the fork ----
   Both methods (art_slot[0], art_slot[1]) sit in one memfd page, like ART's methods in a
   file mapping, and both are stashed (finite stack limit). TWO: the page is stashed once,
   so cleanup maps the clean shared page back (stashing it again would put the copy that
   holds the first hook back last). FOREIGN: a word another writer (ART) changed on the
   stashed page is still there after cleanup. FORK: our fork in rz_fork_pre first syncs that
   word into the backup, so a child or USAP inherits it. */
enum sync_kind { SYNC_TWO, SYNC_FOREIGN, SYNC_FORK };
static uintptr_t fork_saw = 0;

static int t_fork_reads_backup(void) {
  fork_saw = jni_hook_list_count ? ((uintptr_t *)jni_hook_list[0].backup)[5] : 0;

  return 12345;
}

static int art_sync_case(enum sync_kind kind) {
  struct rlimit stack;
  if (getrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  if (stack.rlim_cur == RLIM_INFINITY) {
    stack.rlim_cur = stack.rlim_max == RLIM_INFINITY || stack.rlim_max > 8 << 20 ? 8 << 20 : stack.rlim_max;
    if (setrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  }

  long page = sysconf(_SC_PAGESIZE);
  const uintptr_t origs[2] = { 0x1234, 0x2345 }, foreign = 0x7777;
  int fd = memfd_create("artmethods", 0);
  if (fd == -1 || ftruncate(fd, page) == -1 || pwrite(fd, origs, sizeof(origs), 0) != (ssize_t)sizeof(origs)) return 2;
  art_slot = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
  close(fd);
  if (art_slot == MAP_FAILED) return 2;

  struct JNINativeInterface table = {
    .FindClass = f_FindClass, .GetMethodID = ju_GetMethodID, .GetStaticMethodID = f_GetStaticMethodID,
    .ToReflectedMethod = f_ToReflectedMethod, .CallIntMethod = f_CallIntMethod, .ExceptionCheck = f_ExceptionCheck,
    .ExceptionClear = f_ExceptionClear, .DeleteLocalRef = f_DeleteLocalRef, .GetLongField = ju_GetLongField,
    .RegisterNatives = ju_RegisterNatives
  };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;
  can_hook_jni = true;
  MODIFIER_NATIVE = 0x100;
  art_method_field = (jfieldID)1;
  data_offset = 0;

  answer_second = true;
  do_hook_zygote(env);
  answer_second = false;
  if (art_slot[0] == origs[0] || art_slot[1] == origs[1] || jni_hook_list_count == 0) {
    printf("fixture: slots %#lx %#lx, %zu page(s) stashed\n", (unsigned long)art_slot[0], (unsigned long)art_slot[1], jni_hook_list_count);

    return 2;
  }

  if (kind != SYNC_TWO) art_slot[5] = foreign;

  if (kind == SYNC_FORK) {
    struct zygisk_context ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.env = env;
    ctx.pid = -1;
    g_ctx = &ctx;
    old_fork = t_fork_reads_backup;
    rz_fork_pre(&ctx);
    rz_fork_post(&ctx);
    if (ctx.pid == 12345 && fork_saw == foreign) return 0;

    printf("fork: pid %d, backup word before the fork %#lx (expected %#lx)\n", ctx.pid, (unsigned long)fork_saw, (unsigned long)foreign);

    return 1;
  }

  struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.env = env;
  ctx.pid = 0;
  rz_cleanup(&ctx);

  /* the slots first: reading them faults the page in */
  uintptr_t after[2] = { art_slot[0], art_slot[1] };
  uintptr_t word = art_slot[5];
  uint64_t entry = pagemap_entry(art_slot);
  if (!(entry >> 63 & 1)) return 2;
  bool shared = entry >> 61 & 1;

  if (kind == SYNC_TWO && after[0] == origs[0] && after[1] == origs[1] && shared) return 0;
  if (kind == SYNC_FOREIGN && after[0] == origs[0] && after[1] == origs[1] && word == foreign) return 0;

  printf("after cleanup: slots %#lx %#lx (original %#lx %#lx), word %#lx, page shared %d\n", (unsigned long)after[0], (unsigned long)after[1],
         (unsigned long)origs[0], (unsigned long)origs[1], (unsigned long)word, (int)shared);

  return 1;
}

/* ---- ART page stash when the kernel refuses a step ----
   One method in an anonymous page, a finite stack limit (so the page is stashed). The mmap and
   mremap stand-ins fail one step of stash_art_page or rz_cleanup, or place the first
   reservation away from its hint. MOVE: moving the page to its backup fails. ANON: mapping
   the anonymous copy at the page fails (the page is moved back). In both the page is not
   stashed: the hook goes into the page itself and gets its original entry back at cleanup.
   BACK: moving the backup back at cleanup fails. The page keeps the copy that holds the hook,
   so libzygisk.so must stay mapped. ELSEWHERE: a reservation the kernel placed away from the
   hint is not taken as the backup; the backup is a page reserved at its hint. */
enum stash_case { STASH_MOVE, STASH_ANON, STASH_BACK, STASH_ELSEWHERE };

static int stash_fault_case(enum stash_case kind) {
  struct rlimit stack;
  if (getrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  if (stack.rlim_cur == RLIM_INFINITY) {
    stack.rlim_cur = stack.rlim_max == RLIM_INFINITY || stack.rlim_max > 8 << 20 ? 8 << 20 : stack.rlim_max;
    if (setrlimit(RLIMIT_STACK, &stack) == -1) return 2;
  }

  long page = sysconf(_SC_PAGESIZE);
  const uintptr_t orig = 0x1234;
  art_slot = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (art_slot == MAP_FAILED) return 2;
  art_slot[0] = orig;

  struct JNINativeInterface table = {
    .FindClass = f_FindClass, .GetMethodID = ju_GetMethodID, .GetStaticMethodID = f_GetStaticMethodID,
    .ToReflectedMethod = f_ToReflectedMethod, .CallIntMethod = f_CallIntMethod, .ExceptionCheck = f_ExceptionCheck,
    .ExceptionClear = f_ExceptionClear, .DeleteLocalRef = f_DeleteLocalRef, .GetLongField = ju_GetLongField,
    .RegisterNatives = ju_RegisterNatives
  };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;
  can_hook_jni = true;
  MODIFIER_NATIVE = 0x100;
  art_method_field = (jfieldID)1;
  data_offset = 0;

  if (kind == STASH_MOVE) fail_mremap_call = 1;
  if (kind == STASH_ANON) fail_fixed_mmap = true;
  if (kind == STASH_ELSEWHERE) misplace_hinted_mmap = true;
  mremap_calls = 0;
  do_hook_zygote(env);
  fail_fixed_mmap = misplace_hinted_mmap = false;
  if (art_slot[0] == orig || nativeForkAndSpecialize_orig != (void *)orig) {
    printf("nativeForkAndSpecialize not hooked: slot %#lx, backup %p\n", (unsigned long)art_slot[0], nativeForkAndSpecialize_orig);

    return 1;
  }

  size_t want_stashed = kind == STASH_MOVE || kind == STASH_ANON ? 0 : 1;
  if (jni_hook_list_count != want_stashed) {
    printf("%zu page(s) stashed, expected %zu\n", jni_hook_list_count, want_stashed);

    return 1;
  }

  if (kind == STASH_ELSEWHERE) {
    uintptr_t backup = jni_hook_list[0].backup;
    if (misplaced_at == 0 || backup == misplaced_at) {
      printf("backup at %#lx, the reservation placed away from its hint at %#lx (0: none was placed)\n", (unsigned long)backup, (unsigned long)misplaced_at);

      return 1;
    }
  }

  if (kind == STASH_BACK) fail_mremap_call = mremap_calls + 1;

  struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.env = env;
  ctx.pid = 0;
  enable_unloader = false;
  rz_cleanup(&ctx);
  fail_mremap_call = 0;
  if (!enable_unloader) {
    printf("rz_cleanup did not run to its end\n");

    return 2;
  }

  switch (kind) {
    case STASH_MOVE:
    case STASH_ANON:
    case STASH_ELSEWHERE: if (art_slot[0] == orig && should_unmap_zygisk) return 0; break;
    /* the page still holds the hook: libzygisk.so stays mapped */
    case STASH_BACK: if (art_slot[0] != orig && !should_unmap_zygisk) return 0; break;
  }

  printf("after cleanup: slot %#lx (original %#lx), unmap libzygisk.so %d\n", (unsigned long)art_slot[0], (unsigned long)orig, (int)should_unmap_zygisk);

  return 1;
}

/* ---- PLT hook registration (R15 :668, :685) ---- */
static int (*reenter)(void) = NULL;

static int t_mutex_lock(pthread_mutex_t *m) {
  if (reenter) {
    int (*other)(void) = reenter;
    reenter = NULL;
    other();
  }

  return pthread_mutex_lock(m);
}

static void cb(void) {}
static int register_one(void) { api_plt_hook_register(".*", "symbol", (void *)cb, NULL); return 0; }
static int exclude_one(void) { api_plt_hook_exclude(".*", "symbol"); return 0; }

static int table_race(bool ignore) {
  static struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  pthread_mutex_init(&ctx.hook_info_lock, NULL);
  g_ctx = &ctx;
  if (ignore) ctx.ignore_info_count = MAX_IGNORE_INFO - 1;
  else ctx.register_info_count = MAX_REGISTER_INFO - 1;

  reenter = ignore ? exclude_one : register_one;
  if (ignore) exclude_one();
  else register_one();

  size_t count = ignore ? ctx.ignore_info_count : ctx.register_info_count;
  size_t max = ignore ? MAX_IGNORE_INFO : MAX_REGISTER_INFO;
  if (count == max) return 0;

  printf("%zu entries in a %zu-entry table\n", count, max);

  return 1;
}

/* a module exempts an fd on a fork variant without fds_to_ignore
   (nativeForkAndSpecialize_l, Android 7.1): no write through the
   missing pointer (run in a child: a crash is a failure) */
static jintArray t_new_int_array(JNIEnv *env, jsize n) { (void)env; (void)n; static int arr; return (jintArray)&arr; }
static void t_set_int_region(JNIEnv *env, jintArray a, jsize s, jsize n, const jint *b) { (void)env; (void)a; (void)s; (void)n; (void)b; }
static jsize t_array_length(JNIEnv *env, jarray a) { (void)env; (void)a; return 0; }
static int test_exempt_fd_without_fds_to_ignore(void) {
  pid_t pid = fork();
  if (pid == -1) return 2;
  if (pid == 0) {
    static struct JNINativeInterface table;
    table.NewIntArray = t_new_int_array;
    table.SetIntArrayRegion = t_set_int_region;
    table.GetArrayLength = t_array_length;
    static JNIEnv env = &table;

    static struct app_specialize_args_v5 args;
    args.fds_to_ignore = NULL;

    static struct zygisk_context ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.env = &env;
    ctx.args.app = &args;
    ctx.pid = 1;
    FLAG_SET(&ctx, APP_FORK_AND_SPECIALIZE);
    ctx.exempted_fds[0] = 0;
    ctx.exempted_fds_count = 1;

    rz_sanitize_fds(&ctx);

    _exit(0);
  }

  int status = 0;
  if (waitpid(pid, &status, 0) != pid) return 2;
  if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;

  printf("exempted fd on a variant without fds_to_ignore: child status 0x%x\n", status);

  return 1;
}

/* bionic's fork() in the child: fdsan is off */
static int t_fork_as_child(void) { fdsan_level = 0; return 0; }

/* a module left two fds open before specialization, one owned by a FILE: both are closed, an fd
   zygote had stays open. With fdsan the child has zygote's level back and nothing aborts */
static int leaked_fd_case(bool fdsan) {
  static struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.pid = -1;
  g_ctx = &ctx;
  old_fork = t_fork_as_child;
  has_fdsan = fdsan;

  int kept = open("/dev/null", O_RDONLY);
  rz_fork_pre(&ctx);
  int plain = open("/dev/null", O_RDONLY), owned = open("/dev/null", O_RDONLY);
  if (ctx.pid != 0 || kept == -1 || plain == -1 || owned == -1 || owned >= 1024) return 2;
  if (fdsan) fdsan_tags[owned] = 0x0100000000001234;

  rz_sanitize_fds(&ctx);

  bool kept_open = fcntl(kept, F_GETFD) != -1, plain_open = fcntl(plain, F_GETFD) != -1, owned_open = fcntl(owned, F_GETFD) != -1;
  int want_level = fdsan ? 3 : 0;
  if (kept_open && !plain_open && !owned_open && fdsan_tags[owned] == 0 && fdsan_level == want_level) return 0;

  printf("open: zygote's %d, leaked %d, leaked and owned %d (tag %#llx), fdsan level %d (expected %d)\n", (int)kept_open, (int)plain_open,
         (int)owned_open, (unsigned long long)fdsan_tags[owned], fdsan_level, want_level);

  return 1;
}

static int native_reopens = 0;
static void t_native_reopen(void *_this, void *fail_fn) { (void)_this; (void)fail_fn; native_reopens++; }

/* an open fd of zygote's with an owner tag goes through one of the two reopen hooks, fdsan fatal.
   File gone: the fd becomes /dev/null (close-on-exec), keeps its tag and its owner can close it.
   File still there: the native function gets it untouched */
static int reopen_case(bool reopen_file, bool gone) {
  const uint64_t tag = 0x0100000000001234;
  has_fdsan = true;
  std_string = gone ? "" : "/proc/self/exe";
  old__ZNK18FileDescriptorInfo14ReopenOrDetach = t_native_reopen;
  old__ZNK18FileDescriptorInfo10ReopenFile = t_native_reopen;

  int fd = open("/proc/self/exe", O_RDONLY);
  struct stat before, after, null;
  if (fd == -1 || fd >= 1024 || fstat(fd, &before) == -1 || stat("/dev/null", &null) == -1) return 2;
  fdsan_tags[fd] = tag;
  native_reopens = 0;

  struct FileDescriptorInfo info = { .fd = fd, .open_flags = O_RDONLY };
  if (reopen_file) new__ZNK18FileDescriptorInfo10ReopenFile(&info, NULL);
  else new__ZNK18FileDescriptorInfo14ReopenOrDetach(&info, NULL);

  bool is_open = fstat(fd, &after) == 0;
  bool is_null = is_open && S_ISCHR(after.st_mode) && after.st_rdev == null.st_rdev && fcntl(fd, F_GETFD) == FD_CLOEXEC;
  bool is_same = is_open && after.st_dev == before.st_dev && after.st_ino == before.st_ino && fcntl(fd, F_GETFD) == 0;
  bool tag_kept = fdsan_tags[fd] == tag;
  int closed = t_fdsan_close_with_tag(fd, tag);
  if ((gone ? is_null : is_same) && native_reopens == !gone && tag_kept && closed == 0) return 0;

  printf("%s, file %s: fd open %d, /dev/null %d, untouched %d, tag kept %d, owner's close %d, native calls %d\n", reopen_file ? "ReopenFile" : "ReopenOrDetach",
         gone ? "gone" : "there", (int)is_open, (int)is_null, (int)is_same, (int)tag_kept, closed, native_reopens);

  return 1;
}

/* exemptFd (API v4) answers whether the fd stays open */
static int test_exempt_fd_result(void) {
  static struct zygisk_context ctx;
  static struct app_specialize_args_v5 args;
  static jintArray fds;
  memset(&ctx, 0, sizeof(ctx));
  ctx.args.app = &args;
  g_ctx = &ctx;
  int bad = 0;

  args.fds_to_ignore = &fds;
  FLAG_SET(&ctx, APP_FORK_AND_SPECIALIZE);
  if (api_exempt_fd(5) != true || ctx.exempted_fds_count != 1) { printf("app fork: not exempted\n"); bad = 1; }

  ctx.exempted_fds_count = MAX_EXEMPTED_FDS;
  if (api_exempt_fd(6) != false) { printf("full table: reported exempted\n"); bad = 1; }

  ctx.exempted_fds_count = 0;
  args.fds_to_ignore = NULL;
  if (api_exempt_fd(7) != false) { printf("variant without fds_to_ignore: reported exempted\n"); bad = 1; }

  ctx.flags = 0;
  if (api_exempt_fd(8) != false) { printf("not an app fork: reported exempted\n"); bad = 1; }

  FLAG_SET(&ctx, POST_SPECIALIZE);
  if (api_exempt_fd(9) != true) { printf("post-specialize: reported closed\n"); bad = 1; }

  return bad;
}

/* a class missing on this device: each method reports fnPtr NULL (not
   hooked) and keeps its name and signature, as the Zygisk API documents */
static jclass f_FindClass_missing(JNIEnv *e, const char *n) { (void)e; (void)n; return NULL; }

static int test_jni_missing_class_keeps_names(void) {
  struct JNINativeInterface table = { .FindClass = f_FindClass_missing, .ExceptionClear = f_ExceptionClear };
  JNIEnv env_table = &table;
  JNIEnv *env = &env_table;

  can_hook_jni = true;

  JNINativeMethod methods[2] = {
    { .name = "first", .signature = "()V", .fnPtr = (void *)(uintptr_t)0x9000 },
    { .name = "second", .signature = "(I)I", .fnPtr = (void *)(uintptr_t)0x9001 }
  };

  hook_jni_methods(env, "com/example/Missing", methods, 2);

  if (!methods[0].fnPtr && !methods[1].fnPtr && methods[0].name && strcmp(methods[0].name, "first") == 0 &&
      methods[1].signature && strcmp(methods[1].signature, "(I)I") == 0) return 0;

  printf("fnPtr %p %p, names %s %s\n", methods[0].fnPtr, methods[1].fnPtr, methods[0].name ? methods[0].name : "(null)", methods[1].name ? methods[1].name : "(null)");

  return 1;
}

/* an API v1-v3 hook by path regex (here every library): each matching library is handed to
   PLTI (at its ELF header) before the hook, so the commit succeeds */
static int test_plt_commit_registers_library(void) {
  static struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  pthread_mutex_init(&ctx.hook_info_lock, NULL);
  g_ctx = &ctx;
  zygisk_module_length = 0;

  api_plt_hook_register(".*", "open", (void *)cb, NULL);
  if (ctx.register_info_count != 1) return 2;

  bool ok = api_plt_hook_commit();
  if (ok && plti_known_count > 0 && plti_not_elf == 0) return 0;

  printf("commit %s, %d libraries added, %d not at an ELF header\n", ok ? "ok" : "failed", plti_known_count, plti_not_elf);

  return 1;
}

/* an API v1-v3 commit with nothing registered (only an exclusion) is no
   error, like the v4 commit with an empty list; the exclusion is cleared */
static int test_plt_commit_nothing_registered(void) {
  static struct zygisk_context ctx;
  memset(&ctx, 0, sizeof(ctx));
  pthread_mutex_init(&ctx.hook_info_lock, NULL);
  g_ctx = &ctx;
  zygisk_module_length = 0;

  api_plt_hook_exclude(".*", "open");
  if (ctx.ignore_info_count != 1) return 2;

  bool ok = api_plt_hook_commit();
  bool ok_v4 = api_plt_hook_commit_v4();
  if (ok && ok_v4 && ctx.ignore_info_count == 0) return 0;

  printf("v1-v3 commit %s, v4 commit %s, %zu exclusions left\n", ok ? "ok" : "failed", ok_v4 ? "ok" : "failed", ctx.ignore_info_count);

  return 1;
}

/* a module loaded by CSOLoader is listed at its loaded image, never at
   the mapped copy of its file */
static int test_module_map_uses_loaded_base(void) {
  static char file_copy[64], loaded[64];
  static struct csoloader_elf img;
  img.base = loaded;
  img.header = (ElfW(Ehdr) *)file_copy;
  img.size = sizeof(loaded);

  static struct rezygisk_module mod;
  mod.lib.lib_path = "/data/adb/modules/example/zygisk/arm64-v8a.so";
  mod.lib.img = &img;
  zygisk_modules = &mod;
  zygisk_module_length = 1;

  struct maps_info *maps = get_loaded_libraries();
  if (!maps) return 2;

  for (size_t i = 0; i < maps->length; i++) {
    if (!maps->maps[i].path || strcmp(maps->maps[i].path, mod.lib.lib_path) != 0) continue;
    if (maps->maps[i].start == (uintptr_t)loaded) return 0;

    printf("module listed at %#zx (file copy %p), loaded at %p\n", (size_t)maps->maps[i].start, (void *)file_copy, (void *)loaded);

    return 1;
  }

  printf("module not listed\n");

  return 1;
}

/* the unloader hook of a zygote child: the own PLT hooks are removed, then
   PLTI is released (plti_deinit) */
static int t_setstacksize(void *target, size_t size) { (void)target; (void)size; return 0; }

static int run_unloader(void) {
  old_pthread_attr_setstacksize = t_setstacksize;
  model_expect("pthread_attr_setstacksize", (const void *)t_setstacksize);
  enable_unloader = true;
  should_unmap_zygisk = true;
  zygisk_modules = NULL;

  pthread_attr_t attr;

  return new_pthread_attr_setstacksize(&attr, 0);
}

/* fork has two slots and the restore of the second fails: PLTI freed the
   names of the first and kept them in its table */
static int test_failed_unhook_frees_names_once(void) {
  model_reset();
  model_hook(&plti_ctx, "libandroid_runtime.so", "fork", (void **)&old_fork);
  model_hook(&plti_ctx, "libandroid_runtime.so", "fork", (void **)&old_fork);
  model_hook(&plti_ctx, "libandroid_runtime.so", "strdup", (void **)&old_strdup);
  model_hook(&plti_ctx, "libandroid_runtime.so", "_ZNK18FileDescriptorInfo14ReopenOrDetach", (void **)&old__ZNK18FileDescriptorInfo14ReopenOrDetach);
  model_hook(&plti_ctx, "libart.so", "pthread_attr_setstacksize", (void **)&old_pthread_attr_setstacksize);
  model_fail = "fork";
  model_fail_times = 1;

  run_unloader();

  if (model_deinits == 1 && model_stale_reads == 0 && model_double_frees == 0 && !enable_unloader) return 0;

  printf("deinit %d, freed names read %d, names freed twice %d, unloader %s\n", model_deinits, model_stale_reads, model_double_frees, enable_unloader ? "on" : "off");

  return 1;
}

/* a symbol that was never hooked fails to unhook without freeing anything:
   the hooks after it are still removed. ReopenOrDetach has its backup but
   no slot, as when PLTI wrote the backup (plti.c:339-341) and then failed
   to set the GOT entry (plti.c:344-361) */
static int test_unmatched_unhook_keeps_unhooking(void) {
  model_reset();
  model_hook(&plti_ctx, "libandroid_runtime.so", "fork", (void **)&old_fork);
  model_hook(&plti_ctx, "libandroid_runtime.so", "fork", (void **)&old_fork);
  model_hook(&plti_ctx, "libandroid_runtime.so", "strdup", (void **)&old_strdup);
  model_hook(&plti_ctx, "libart.so", "pthread_attr_setstacksize", (void **)&old_pthread_attr_setstacksize);
  model_backup("_ZNK18FileDescriptorInfo14ReopenOrDetach", (void **)&old__ZNK18FileDescriptorInfo14ReopenOrDetach);

  run_unloader();

  if (model_was_removed("fork") && model_was_removed("strdup") && model_was_removed("pthread_attr_setstacksize") &&
      model_deinits == 1 && model_stale_reads == 0 && model_double_frees == 0 && !enable_unloader) return 0;

  printf("removed %d hooks, deinit %d, freed names read %d, names freed twice %d, unloader %s\n", model_removed_count, model_deinits, model_stale_reads, model_double_frees, enable_unloader ? "on" : "off");

  return 1;
}

/* zygote: property_get calls the unloader setup, which unhooks property_get.
   The module paths stay empty: no module loads, each read is only counted. */
static int t_property_get(const char *key, char *value, const char *default_value) { (void)key; (void)value; (void)default_value; return 0; }

/* zygote registers its hooks through hook_functions; absent names symbols
   libandroid_runtime.so does not have */
static void zygote_init_hooks_without(const char *absent1, const char *absent2) {
  model_reset();
  model_absent[0] = absent1;
  model_absent[1] = absent2;
  hook_functions();
  old_property_get = t_property_get;
  model_expect("property_get", (const void *)t_property_get);
  module_reads = 0;
}

static void zygote_init_hooks(void) {
  zygote_init_hooks_without(NULL, NULL);
}

/* the unhook of property_get fails in zygote and again in the child: later
   property_get calls do not load the modules again, and the child does not
   unmap libzygisk.so while property_get is still hooked into it */
static int test_property_get_unhook_fails(void) {
  zygote_init_hooks();
  model_fail = "property_get";
  model_fail_times = 2;

  char value[92];
  new_property_get("ro.example", value, "");
  new_property_get("ro.example", value, "");

  run_unloader();

  bool unmapped = enable_unloader;
  if (module_reads == 1 && (!unmapped || model_was_removed("property_get"))) return 0;

  printf("modules read %d times, libzygisk.so %s, property_get hook %s\n", module_reads, unmapped ? "unmapped" : "kept", model_was_removed("property_get") ? "removed" : "still in place");

  return 1;
}

/* the unhook of property_get succeeds in zygote: the child's unloader
   removes the other hooks and unmaps libzygisk.so */
static int test_property_get_unhooked_once(void) {
  zygote_init_hooks();

  char value[92];
  new_property_get("ro.example", value, "");

  run_unloader();

  if (module_reads == 1 && model_removed_count == 5 && enable_unloader && model_stale_reads == 0) return 0;

  printf("modules read %d times, %d hooks removed, libzygisk.so %s\n", module_reads, model_removed_count, enable_unloader ? "unmapped" : "kept");

  return 1;
}

/* Android 18: libandroid_runtime.so has ReopenFile instead of
   ReopenOrDetach. Zygote hooks ReopenFile, and the child's unloader
   removes it with the other hooks and unmaps libzygisk.so */
static int test_reopen_file_unhooked(void) {
  zygote_init_hooks_without("_ZNK18FileDescriptorInfo14ReopenOrDetach", NULL);

  char value[92];
  new_property_get("ro.example", value, "");

  run_unloader();

  if (model_was_removed("_ZNK18FileDescriptorInfo10ReopenFile") && model_removed_count == 5 && enable_unloader && model_stale_reads == 0) return 0;

  printf("ReopenFile hook %s, %d hooks removed, libzygisk.so %s\n", model_was_removed("_ZNK18FileDescriptorInfo10ReopenFile") ? "removed" : "not removed",
         model_removed_count, enable_unloader ? "unmapped" : "kept");

  return 1;
}

/* neither ReopenOrDetach nor ReopenFile could be hooked: the child's
   unloader still removes the other hooks, and keeps libzygisk.so mapped */
static int test_no_reopen_hook_keeps_zygisk(void) {
  zygote_init_hooks_without("_ZNK18FileDescriptorInfo14ReopenOrDetach", "_ZNK18FileDescriptorInfo10ReopenFile");

  char value[92];
  new_property_get("ro.example", value, "");

  run_unloader();

  if (model_was_removed("fork") && model_was_removed("strdup") && model_was_removed("pthread_attr_setstacksize") &&
      model_removed_count == 4 && !enable_unloader && model_stale_reads == 0) return 0;

  printf("%d hooks removed, libzygisk.so %s\n", model_removed_count, enable_unloader ? "unmapped" : "kept");

  return 1;
}

/* a library with both ReopenOrDetach and ReopenFile, and one with only
   ReopenFile: when the child's unloader unmaps libzygisk.so, no hook
   pointing into it is left in a GOT */
static int test_unmap_leaves_no_hook(void) {
  const char *absent[2] = { NULL, "_ZNK18FileDescriptorInfo14ReopenOrDetach" };
  int bad = 0;

  for (int i = 0; i < 2; i++) {
    zygote_init_hooks_without(absent[i], NULL);

    char value[92];
    new_property_get("ro.example", value, "");

    run_unloader();

    if (!enable_unloader) { printf("%s: libzygisk.so kept\n", absent[i] ? "ReopenFile only" : "both symbols"); bad = 1; }
    else if (model_left_at_deinit != 0) { printf("%s: %zu hooks left when libzygisk.so is unmapped\n", absent[i] ? "ReopenFile only" : "both symbols", model_left_at_deinit); bad = 1; }

    old__ZNK18FileDescriptorInfo14ReopenOrDetach = NULL;
    old__ZNK18FileDescriptorInfo10ReopenFile = NULL;
    old_fork = NULL;
    old_strdup = NULL;
    old_property_get = NULL;
    old_pthread_attr_setstacksize = NULL;
    unloader_hooked = false;
    property_get_hooked = false;
  }

  return bad;
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;

  setvbuf(stdout, NULL, _IONBF, 0);

  if (strcmp(argv[1], "remove_failed_modules") == 0) return test_remove_failed_modules();
  if (strcmp(argv[1], "companion_index_after_failed_removal") == 0) return test_companion_index_after_failed_removal();
  if (strcmp(argv[1], "unregistered_module_skipped") == 0) return test_unregistered_module_skipped();
  if (strcmp(argv[1], "isolated_without_data_dir") == 0) return test_isolated_without_data_dir();
  if (strcmp(argv[1], "fork_parent_releases_name") == 0) return test_fork_parent_releases_name();
  if (strcmp(argv[1], "top_app_before_fifo_ui") == 0) return test_top_app_before_fifo_ui();
  if (strcmp(argv[1], "app_fork_fails") == 0) return test_fork_fails(false);
  if (strcmp(argv[1], "server_fork_fails") == 0) return test_fork_fails(true);
  if (strcmp(argv[1], "specialize_in_place") == 0) return test_specialize_in_place();
  if (strcmp(argv[1], "jni_table_full") == 0) return test_jni_table_full();
  if (strcmp(argv[1], "jni_hook_page_restored") == 0) return test_jni_hook_page_restored();
  if (strcmp(argv[1], "jni_unstashed_zygote_restored") == 0) return jni_unstashed_case(UNSTASHED_ZYGOTE);
  if (strcmp(argv[1], "jni_unstashed_later_stashed_restored") == 0) return jni_unstashed_case(UNSTASHED_LATER_STASHED);
  if (strcmp(argv[1], "jni_unstashed_module_kept") == 0) return jni_unstashed_case(UNSTASHED_MODULE);
  if (strcmp(argv[1], "jni_unstashed_untracked_mapped") == 0) return jni_unstashed_case(UNSTASHED_UNTRACKED);
  if (strcmp(argv[1], "art_page_stashed_once") == 0) return art_sync_case(SYNC_TWO);
  if (strcmp(argv[1], "art_page_foreign_word_kept") == 0) return art_sync_case(SYNC_FOREIGN);
  if (strcmp(argv[1], "art_page_synced_before_fork") == 0) return art_sync_case(SYNC_FORK);
  if (strcmp(argv[1], "art_page_move_fails") == 0) return stash_fault_case(STASH_MOVE);
  if (strcmp(argv[1], "art_page_anon_map_fails") == 0) return stash_fault_case(STASH_ANON);
  if (strcmp(argv[1], "art_page_move_back_fails") == 0) return stash_fault_case(STASH_BACK);
  if (strcmp(argv[1], "art_page_reserved_elsewhere") == 0) return stash_fault_case(STASH_ELSEWHERE);
  if (strcmp(argv[1], "jni_missing_class_keeps_names") == 0) return test_jni_missing_class_keeps_names();
  if (strcmp(argv[1], "register_table_race") == 0) return table_race(false);
  if (strcmp(argv[1], "exclude_table_race") == 0) return table_race(true);
  if (strcmp(argv[1], "module_map_uses_loaded_base") == 0) return test_module_map_uses_loaded_base();
  if (strcmp(argv[1], "plt_commit_registers_library") == 0) return test_plt_commit_registers_library();
  if (strcmp(argv[1], "plt_commit_nothing_registered") == 0) return test_plt_commit_nothing_registered();
  if (strcmp(argv[1], "exempt_fd_without_fds_to_ignore") == 0) return test_exempt_fd_without_fds_to_ignore();
  if (strcmp(argv[1], "exempt_fd_result") == 0) return test_exempt_fd_result();
  if (strcmp(argv[1], "leaked_fd_closed_as_owner") == 0) return leaked_fd_case(true);
  if (strcmp(argv[1], "leaked_fd_closed_without_fdsan") == 0) return leaked_fd_case(false);
  if (strcmp(argv[1], "reopen_or_detach_gone_file") == 0) return reopen_case(false, true);
  if (strcmp(argv[1], "reopen_file_gone_file") == 0) return reopen_case(true, true);
  if (strcmp(argv[1], "reopen_present_file") == 0) return reopen_case(false, false) | reopen_case(true, false);
  if (strcmp(argv[1], "failed_unhook_frees_names_once") == 0) return test_failed_unhook_frees_names_once();
  if (strcmp(argv[1], "unmatched_unhook_keeps_unhooking") == 0) return test_unmatched_unhook_keeps_unhooking();
  if (strcmp(argv[1], "property_get_unhook_fails") == 0) return test_property_get_unhook_fails();
  if (strcmp(argv[1], "property_get_unhooked_once") == 0) return test_property_get_unhooked_once();
  if (strcmp(argv[1], "reopen_file_unhooked") == 0) return test_reopen_file_unhooked();
  if (strcmp(argv[1], "no_reopen_hook_keeps_zygisk") == 0) return test_no_reopen_hook_keeps_zygisk();
  if (strcmp(argv[1], "unmap_leaves_no_hook") == 0) return test_unmap_leaves_no_hook();

  return 2;
}
