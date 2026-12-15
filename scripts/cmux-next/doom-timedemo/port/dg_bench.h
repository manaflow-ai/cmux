// dg_bench: shared helpers for the doom-bench backends (null, kitty, cocoa).
// GPL-2.0, same as doomgeneric.
#ifndef DG_BENCH_H
#define DG_BENCH_H

#include <stdint.h>

// Monotonic milliseconds since first call.
uint32_t dgb_ticks_ms(void);
void dgb_sleep_ms(uint32_t ms);

// Frame counter. Call dgb_init() once from DG_Init with the backend name and
// dgb_frame() once per DG_DrawFrame. Reporting:
//   -fps            print "fps N surface=NAME frames=TOTAL" to stderr each second
//   -fpsfile PATH   append the same line to PATH each second
// At exit a "frames drawn N in M ms (F fps)" line goes to stderr always.
void dgb_init(const char *surface);
void dgb_frame(void);

#endif
