// cmux-classic-worker: Classic re-runs itself for work that may crash or hang (paste preparation, sidebar
// rendering, Simulator). Inside cmux its program is a bundle, which cannot be run, so this loads it and hands over.
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    char real[PATH_MAX];
    if (_NSGetExecutablePath(path, &size) != 0 || realpath(path, real) == NULL) return 70;
    char *slash = strrchr(real, '/');
    if (slash == NULL || (size_t)(slash - real) + sizeof "/CmuxClassic" > sizeof real) return 70;
    strcpy(slash, "/CmuxClassic");
    void *image = dlopen(real, RTLD_NOW | RTLD_LOCAL);
    if (image == NULL) {
        fprintf(stderr, "cmux-classic-worker: %s\n", dlerror());
        return 70;
    }
    void (*run)(void) = (void (*)(void))dlsym(image, "cmux_classic_worker_main");
    if (run == NULL) return 70;
    run();
    // It returns only for arguments that name no worker.
    return 64;
}
