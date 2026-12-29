#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>
static void slow(const char *what, int fd) {
  char link[64], path[512] = "?", line[700]; struct timeval t; gettimeofday(&t, 0);
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(link, path, sizeof path - 1); if (n > 0) path[n] = 0;
  const char *log = getenv("DIAG_SYNC_LOG"), *ms = getenv("DIAG_SYNC_MS");
  if (log) { int o = open(log, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
    if (o >= 0) { int l = snprintf(line, sizeof line, "%ld%03ld %d %s %s\n", (long)t.tv_sec, (long)t.tv_usec / 1000, getpid(), what, path); (void)!write(o, line, l); close(o); } }
  if (ms) usleep(atoi(ms) * 1000);
}
int fsync(int fd) { slow("fsync", fd); return ((int (*)(int))dlsym(RTLD_NEXT, "fsync"))(fd); }
int fdatasync(int fd) { slow("fdatasync", fd); return ((int (*)(int))dlsym(RTLD_NEXT, "fdatasync"))(fd); }
