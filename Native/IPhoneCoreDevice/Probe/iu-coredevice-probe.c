// iu-coredevice-probe: the host side of the iPhone cable shim, as the shipping helper would be. It
//   1. finds Xcode's CoreDevice frameworks and reads their version,
//   2. dlopens them RTLD_GLOBAL, then dlopens the shim (built with -undefined dynamic_lookup), so a CoreDevice that
//      lacks a symbol the shim needs fails here, with the symbol's name, instead of crashing later,
//   3. checks the shim's ABI version, then runs one command through the shim's C functions.
// Every result is one JSON line on stdout. Commands:
//   probe info
//   probe list
//   probe demo UDID OUTDIR [frames N] [action none|home|swipe|tap X Y|key USAGE] [hold MS]
// The demo opens the phone, starts the stream, saves N frames (timed), sends the action, and times when the screen
// shows it (frames polled until they differ from the frame before the action).
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <libgen.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define COREDEVICE "/Library/Developer/PrivateFrameworks/CoreDevice.framework"
static const char *frameworks[] = {
    COREDEVICE "/Versions/A/CoreDevice",
    "/Library/Developer/PrivateFrameworks/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities",
    COREDEVICE "/Versions/A/Frameworks/CoreDeviceMediaStreamSupport.framework/Versions/A/CoreDeviceMediaStreamSupport",
};
#define SHIM_ABI 2

typedef char *(*str_fn)(void);
typedef char *(*open_fn)(const char *);
typedef char *(*h_int_fn)(int, int);
typedef char *(*frame_fn)(int, const char *, int);
typedef char *(*h_fn)(int);
typedef char *(*touch_fn)(int, double, double, int);
typedef char *(*button_fn)(int, int, int, int);
typedef char *(*key_fn)(int, int, int);
typedef char *(*raw_fn)(int, const char *, int, int);
typedef double (*diff_fn)(const char *, const char *);
typedef int (*abi_fn)(void);
typedef void (*free_fn)(char *);
typedef void (*close_fn)(int);

static struct {
    abi_fn abi; str_fn list; open_fn open; h_int_fn stream_start; frame_fn frame; h_fn stream_stop;
    touch_fn touch; button_fn button; key_fn key; raw_fn raw; raw_fn piggy; diff_fn diff; free_fn free_; close_fn close_;
} shim;

static int g_argc;
static char **g_argv;
static double t0;

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6 - t0;
}

static void emit(const char *step, char *result) {
    printf("{\"step\":\"%s\",\"t\":%.1f,\"result\":%s}\n", step, now_ms(), result ? result : "null");
    fflush(stdout);
}

static void emit_free(const char *step, char *result) {
    emit(step, result);
    if (result) shim.free_(result);
}

static int json_ok(const char *s) { return s && strstr(s, "\"ok\":true") != NULL; }

static double json_num(const char *s, const char *key) {
    char pattern[64];
    snprintf(pattern, sizeof pattern, "\"%s\":", key);
    const char *p = s ? strstr(s, pattern) : NULL;
    return p ? atof(p + strlen(pattern)) : -1;
}

static int json_int(const char *s, const char *key) { return (int)json_num(s, key); }

static char *coredevice_version(void) {
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, CFSTR(COREDEVICE), kCFURLPOSIXPathStyle, true);
    CFDictionaryRef info = url ? CFBundleCopyInfoDictionaryForURL(url) : NULL;
    static char version[64] = "";
    if (info) {
        CFStringRef v = CFDictionaryGetValue(info, CFSTR("CFBundleVersion"));
        if (v) CFStringGetCString(v, version, sizeof version, kCFStringEncodingUTF8);
        CFRelease(info);
    }
    if (url) CFRelease(url);
    return version;
}

static int load(void) {
    const char *version = coredevice_version();
    if (!*version) {
        printf("{\"step\":\"load\",\"ok\":false,\"error\":\"Xcode's CoreDevice is not installed (%s)\"}\n", COREDEVICE);
        return 0;
    }
    for (size_t i = 0; i < sizeof frameworks / sizeof *frameworks; i++) {
        if (!dlopen(frameworks[i], RTLD_NOW | RTLD_GLOBAL)) {
            printf("{\"step\":\"load\",\"ok\":false,\"coredevice\":\"%s\",\"error\":\"%s\"}\n", version, dlerror());
            return 0;
        }
    }
    char shim_path[4096];
    const char *env = getenv("IU_CD_SHIM");
    if (env) {
        snprintf(shim_path, sizeof shim_path, "%s", env);
    } else {
        char exe[4096];
        uint32_t size = sizeof exe;
        _NSGetExecutablePath(exe, &size);
        snprintf(shim_path, sizeof shim_path, "%s/libIPhoneCoreDeviceShim.dylib", dirname(exe));
    }
    double before = now_ms();
    void *handle = dlopen(shim_path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        // The shipping host reports this as "cable input needs a newer cmux for this Xcode" and offers Bluetooth.
        const char *error = dlerror();
        printf("{\"step\":\"load\",\"ok\":false,\"incompatible\":true,\"coredevice\":\"%s\",\"error\":\"", version);
        for (const char *c = error; *c; c++) putchar(*c == '"' ? '\'' : *c);
        printf("\"}\n");
        return 0;
    }
#define SYM(field, name) shim.field = dlsym(handle, name); if (!shim.field) { printf("{\"step\":\"load\",\"ok\":false,\"error\":\"shim lacks %s\"}\n", name); return 0; }
    SYM(abi, "iu_cd_abi_version") SYM(list, "iu_cd_list") SYM(open, "iu_cd_open")
    SYM(stream_start, "iu_cd_stream_start") SYM(frame, "iu_cd_stream_frame") SYM(stream_stop, "iu_cd_stream_stop")
    SYM(touch, "iu_cd_touch") SYM(button, "iu_cd_button") SYM(key, "iu_cd_key") SYM(diff, "iu_cd_image_diff")
    SYM(raw, "iu_cd_raw_stream") SYM(piggy, "iu_cd_piggy_stream") SYM(free_, "iu_cd_free") SYM(close_, "iu_cd_close")
    if (shim.abi() != SHIM_ABI) {
        printf("{\"step\":\"load\",\"ok\":false,\"error\":\"shim ABI %d, host wants %d\"}\n", shim.abi(), SHIM_ABI);
        return 0;
    }
    printf("{\"step\":\"load\",\"ok\":true,\"coredevice\":\"%s\",\"shimABI\":%d,\"loadMs\":%.1f}\n", version, shim.abi(),
           now_ms() - before);
    fflush(stdout);
    return 1;
}

static char *frame_to(int session, const char *dir, const char *name, char *path_out, size_t cap) {
    snprintf(path_out, cap, "%s/%s.png", dir, name);
    return shim.frame(session, path_out, 3000);
}

static void tap_or_drag(int session, double x0, double y0, double x1, double y1, int steps, int hold_ms) {
    emit_free("touchDown", shim.touch(session, x0, y0, 0));
    for (int i = 1; i <= steps; i++) {
        usleep((useconds_t)(hold_ms * 1000 / (steps ? steps : 1)));
        double f = (double)i / steps;
        emit_free("touchMove", shim.touch(session, x0 + (x1 - x0) * f, y0 + (y1 - y0) * f, 1));
    }
    if (!steps && hold_ms) usleep((useconds_t)hold_ms * 1000);
    emit_free("touchUp", shim.touch(session, x1, y1, 2));
}

static void press(int session, int page, int usage) {
    emit_free("buttonDown", shim.button(session, page, usage, 1));
    usleep(80 * 1000);
    emit_free("buttonUp", shim.button(session, page, usage, 0));
}

static void demo(const char *udid, const char *dir) {
    int frames = 10, hold = 0;
    const char *action = "none";
    double ax = 0.5, ay = 0.5;
    int key_usage = 0;
    for (int i = 4; i < g_argc; i++) {
        if (!strcmp(g_argv[i], "frames") && i + 1 < g_argc) frames = atoi(g_argv[++i]);
        else if (!strcmp(g_argv[i], "hold") && i + 1 < g_argc) hold = atoi(g_argv[++i]);
        else if (!strcmp(g_argv[i], "action") && i + 1 < g_argc) {
            action = g_argv[++i];
            if (!strcmp(action, "tap") && i + 2 < g_argc) { ax = atof(g_argv[++i]); ay = atof(g_argv[++i]); }
            if (!strcmp(action, "key") && i + 1 < g_argc) key_usage = (int)strtol(g_argv[++i], NULL, 0);
        }
    }
    mkdir(dir, 0755);
    char *r = shim.open(udid);
    int ok = json_ok(r);
    int session = json_int(r, "session");
    emit_free("open", r);
    if (!ok) return;

    r = shim.stream_start(session, 20000);
    ok = json_ok(r);
    emit_free("streamStart", r);
    char path[4096], before[4096], after[4096];
    if (ok) {
        double sum = 0;
        int got = 0;
        for (int i = 0; i < frames; i++) {
            char name[64];
            snprintf(name, sizeof name, "frame-%03d", i);
            r = frame_to(session, dir, name, path, sizeof path);
            if (json_ok(r)) { sum += json_num(r, "ms"); got++; }
            emit_free("frame", r);
        }
        if (got) printf("{\"step\":\"frameSummary\",\"frames\":%d,\"meanRequestMs\":%.1f}\n", got, sum / got);
    }

    if (strcmp(action, "none")) {
        if (ok) { r = frame_to(session, dir, "before", before, sizeof before); emit_free("before", r); }
        double sent = now_ms();
        if (!strcmp(action, "home")) press(session, 0x0C, 0x40);
        else if (!strcmp(action, "swipe")) tap_or_drag(session, 0.85, 0.5, 0.15, 0.5, 8, hold ? hold : 160);
        else if (!strcmp(action, "swipeback")) tap_or_drag(session, 0.15, 0.5, 0.85, 0.5, 8, hold ? hold : 160);
        else if (!strcmp(action, "tap")) tap_or_drag(session, ax, ay, ax, ay, 0, hold);
        else if (!strcmp(action, "key")) {
            emit_free("keyDown", shim.key(session, key_usage, 1));
            emit_free("keyUp", shim.key(session, key_usage, 0));
        }
        double delivered = now_ms();
        if (ok) {
            double seen = -1, best = 0;
            for (int i = 0; i < 60 && seen < 0; i++) {
                char name[64];
                snprintf(name, sizeof name, "after-%02d", i);
                r = frame_to(session, dir, name, after, sizeof after);
                double t = now_ms();
                double d = json_ok(r) ? shim.diff(before, after) : -1;
                if (d > best) best = d;
                printf("{\"step\":\"afterFrame\",\"i\":%d,\"t\":%.1f,\"sinceSendMs\":%.1f,\"diff\":%.4f}\n", i, t, t - sent, d);
                if (r) shim.free_(r);
                if (d > 0.02) seen = t - sent;
            }
            printf("{\"step\":\"actionSummary\",\"action\":\"%s\",\"sendMs\":%.1f,\"visibleAfterMs\":%.1f,\"maxDiff\":%.4f}\n",
                   action, delivered - sent, seen, best);
        } else {
            printf("{\"step\":\"actionSummary\",\"action\":\"%s\",\"sendMs\":%.1f}\n", action, delivered - sent);
        }
    }
    if (ok) emit_free("streamStop", shim.stream_stop(session));
    shim.close_(session);
}

static double uptime_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

// A timed swipe on its own thread while the receiver runs: swipe at `at` ms, swipe back 2 s later, repeated
// `count` times. Prints each touch-down's uptime so decoded-frame times can be lined up with it.
static struct { int session, at, count; } g_act;
static void *action_thread(void *unused) {
    (void)unused;
    usleep((useconds_t)g_act.at * 1000);
    for (int k = 0; k < g_act.count; k++) {
        int back = k % 2;
        double x0 = back ? 0.15 : 0.85, x1 = back ? 0.85 : 0.15;
        double sent = uptime_ms();
        char *r = shim.touch(g_act.session, x0, 0.5, 0);
        double done = uptime_ms();
        printf("{\"step\":\"swipe\",\"k\":%d,\"downSentUptimeMs\":%.1f,\"downCallMs\":%.1f}\n", k, sent, done - sent);
        fflush(stdout);
        if (r) shim.free_(r);
        for (int i = 1; i <= 8; i++) {
            usleep(20 * 1000);
            r = shim.touch(g_act.session, x0 + (x1 - x0) * i / 8.0, 0.5, 1); if (r) shim.free_(r);
        }
        r = shim.touch(g_act.session, x1, 0.5, 2); if (r) shim.free_(r);
        usleep(2000 * 1000);
    }
    return NULL;
}

// raw|piggy UDID DIR [dur MS] [frames N] [swipeat MS] [swipes N]: open the phone, receive and decode the screen
// stream ourselves (no AVConference decode, no entitlement), save N PNG frames with timing.
static void raw_stream(const char *udid, const char *dir, int piggy) {
    int dur = 8000, frames = 10, at = -1, count = 2;
    for (int i = 4; i < g_argc; i++) {
        if (!strcmp(g_argv[i], "dur") && i + 1 < g_argc) dur = atoi(g_argv[++i]);
        else if (!strcmp(g_argv[i], "frames") && i + 1 < g_argc) frames = atoi(g_argv[++i]);
        else if (!strcmp(g_argv[i], "swipeat") && i + 1 < g_argc) at = atoi(g_argv[++i]);
        else if (!strcmp(g_argv[i], "swipes") && i + 1 < g_argc) count = atoi(g_argv[++i]);
    }
    mkdir(dir, 0755);
    char *r = shim.open(udid);
    int ok = json_ok(r);
    int session = json_int(r, "session");
    emit_free("open", r);
    if (!ok) return;
    printf("{\"step\":\"receiveStart\",\"uptimeMs\":%.1f}\n", uptime_ms());
    fflush(stdout);
    pthread_t act;
    if (at >= 0) { g_act.session = session; g_act.at = at; g_act.count = count; pthread_create(&act, NULL, action_thread, NULL); }
    emit_free(piggy ? "piggyStream" : "rawStream", (piggy ? shim.piggy : shim.raw)(session, dir, dur, frames));
    if (piggy) emit_free("streamStop", shim.stream_stop(session));
    shim.close_(session);
}

static void *run(void *unused) {
    (void)unused;
    const char *command = g_argc > 1 ? g_argv[1] : "info";
    if (!load()) exit(2);
    if (!strcmp(command, "list")) emit_free("list", shim.list());
    else if (!strcmp(command, "demo") && g_argc > 3) demo(g_argv[2], g_argv[3]);
    else if (!strcmp(command, "raw") && g_argc > 3) raw_stream(g_argv[2], g_argv[3], 0);
    else if (!strcmp(command, "piggy") && g_argc > 3) raw_stream(g_argv[2], g_argv[3], 1);
    fflush(stdout);
    exit(0);
}

int main(int argc, char **argv) {
    g_argc = argc;
    g_argv = argv;
    t0 = 0;
    t0 = now_ms();
    pthread_t thread;
    pthread_create(&thread, NULL, run, NULL);
    // CoreDevice and AVConference deliver some callbacks on the main queue; keep it turning.
    CFRunLoopRun();
    return 0;
}
