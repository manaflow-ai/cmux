// dg_bench: shared helpers for the doom-bench backends. GPL-2.0.
#include "dg_bench.h"
#include "m_argv.h"

#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static uint64_t base_ns;
static const char *surface_name = "unknown";
static int fps_stderr;
static FILE *fps_file;
static uint64_t frames_total, frames_window;
static uint32_t window_start_ms, first_frame_ms;

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

uint32_t dgb_ticks_ms(void)
{
    if (base_ns == 0)
        base_ns = now_ns();
    // +1 so doom's I_GetTime never sees basetime == 0 on the first call.
    return (uint32_t)((now_ns() - base_ns) / 1000000ull) + 1;
}

void dgb_sleep_ms(uint32_t ms)
{
    usleep(ms * 1000);
}

static void report_exit(void)
{
    uint32_t span = dgb_ticks_ms() - first_frame_ms;
    double fps = span ? (double)frames_total * 1000.0 / span : 0.0;
    fprintf(stderr, "frames drawn %llu in %u ms (%.1f fps) surface=%s\n",
            (unsigned long long)frames_total, span, fps, surface_name);
    if (fps_file)
        fflush(fps_file);
}

void dgb_init(const char *surface)
{
    int p;
    surface_name = surface;
    fps_stderr = M_CheckParm("-fps") > 0;
    p = M_CheckParmWithArgs("-fpsfile", 1);
    if (p > 0)
    {
        fps_file = fopen(myargv[p + 1], "a");
        if (!fps_file)
            perror("fpsfile");
    }
    dgb_ticks_ms();
    atexit(report_exit);
}

void dgb_frame(void)
{
    uint32_t now = dgb_ticks_ms();
    if (frames_total == 0)
    {
        first_frame_ms = now;
        window_start_ms = now;
    }
    frames_total++;
    frames_window++;
    if (now - window_start_ms >= 1000)
    {
        double fps = (double)frames_window * 1000.0 / (now - window_start_ms);
        if (fps_stderr)
            fprintf(stderr, "fps %.1f surface=%s frames=%llu\n", fps,
                    surface_name, (unsigned long long)frames_total);
        if (fps_file)
        {
            fprintf(fps_file, "fps %.1f surface=%s frames=%llu\n", fps,
                    surface_name, (unsigned long long)frames_total);
            fflush(fps_file);
        }
        frames_window = 0;
        window_start_ms = now;
    }
}
