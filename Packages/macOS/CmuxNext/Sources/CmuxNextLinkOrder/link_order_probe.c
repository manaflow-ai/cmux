// The link order probe; see include/CmuxNextLinkOrder.h. Compiled only into a CMUX_LINK_ORDER_PROBE build:
// any other build gets an empty object (no initializer, no symbol), so a shipped app runs nothing of it.
#ifdef CMUX_LINK_ORDER_PROBE

#include <dlfcn.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// The probe's own functions are never instrumented: a guard call inside the guard would recurse.
#define CMUX_LO_NO_COVERAGE __attribute__((no_sanitize("coverage"), used))

// First calls, in order. 4M functions is more than the app has; past it the rest are dropped.
enum { kCapacity = 1 << 22 };
static void *g_first_calls[kCapacity];
static _Atomic size_t g_count;
static _Atomic int g_written;
// $CMUX_LINK_ORDER_OUT and $CMUX_LINK_ORDER_DUMP_MS, copied at load (see cmux_lo_start).
static char g_out_path[PATH_MAX];
static long g_dump_ms = 8000;

// Each instrumented function has one guard; give every guard a non-zero id once, per image.
CMUX_LO_NO_COVERAGE void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
    static uint32_t next;
    if (start == stop || *start) return;
    for (uint32_t *guard = start; guard < stop; guard++) *guard = ++next;
}

// A function's first run records its address and zeroes its guard, so later runs return at once.
// Two threads racing on one guard can record it twice; link-order.py keeps the first.
CMUX_LO_NO_COVERAGE void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
    if (!*guard) return;
    *guard = 0;
    size_t slot = atomic_fetch_add_explicit(&g_count, 1, memory_order_relaxed);
    if (slot < kCapacity) g_first_calls[slot] = __builtin_return_address(0);
}

// One line per first call: the image's path, a tab, the address's offset from that image's Mach-O
// header in hex. The first writer wins (the timer or the process's exit).
CMUX_LO_NO_COVERAGE static void cmux_lo_write(void) {
    if (atomic_exchange(&g_written, 1)) return;
    if (!g_out_path[0]) return;
    FILE *out = fopen(g_out_path, "w");
    // Said on stderr, which the measure script keeps as app.log: a silent failure here read as "no first calls".
    if (!out) { perror("cmux link order probe: fopen $CMUX_LINK_ORDER_OUT"); return; }
    size_t count = atomic_load(&g_count);
    if (count > kCapacity) count = kCapacity;
    for (size_t i = 0; i < count; i++) {
        Dl_info info;
        if (!g_first_calls[i] || !dladdr(g_first_calls[i], &info) || !info.dli_fname) continue;
        fprintf(out, "%s\t%lx\n", info.dli_fname,
                (unsigned long)((uintptr_t)g_first_calls[i] - (uintptr_t)info.dli_fbase));
    }
    fclose(out);
}

// $CMUX_LINK_ORDER_DUMP_MS (default 8000) after the image loaded: launch has drawn its first frame by then.
CMUX_LO_NO_COVERAGE static void *cmux_lo_timer(void *unused) {
    (void)unused;
    long wait_ms = g_dump_ms;
    if (wait_ms > 0) usleep((useconds_t)(wait_ms * 1000));
    cmux_lo_write();
    return 0;
}

// Both variables are read here, before main: the app's launch strips inherited CMUX_* variables
// (LaunchIdentity.stripInheritedEnvironment), so a later getenv finds nothing and the probe wrote no file.
CMUX_LO_NO_COVERAGE __attribute__((constructor)) static void cmux_lo_start(void) {
    const char *path = getenv("CMUX_LINK_ORDER_OUT");
    if (!path || !*path || strlen(path) >= sizeof g_out_path) return;
    fprintf(stderr, "cmux link order probe: first calls go to %s (uid %d)\n", path, (int)getuid());
    memcpy(g_out_path, path, strlen(path) + 1);
    const char *ms = getenv("CMUX_LINK_ORDER_DUMP_MS");
    if (ms && *ms) g_dump_ms = strtol(ms, 0, 10);
    atexit(cmux_lo_write);
    pthread_t thread;
    if (pthread_create(&thread, 0, cmux_lo_timer, 0) == 0) pthread_detach(thread);
}

#else
// ISO C wants a declaration in every file; a typedef adds no symbol.
typedef int cmux_next_link_order_off;
#endif
