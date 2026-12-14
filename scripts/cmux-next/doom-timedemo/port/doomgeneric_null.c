// doomgeneric null backend: no window, no output. For headless -timedemo.
// GPL-2.0.
#include "doomgeneric.h"
#include "dg_bench.h"

void DG_Init(void) { dgb_init("headless"); }
void DG_DrawFrame(void) { dgb_frame(); }
void DG_SleepMs(uint32_t ms) { dgb_sleep_ms(ms); }
uint32_t DG_GetTicksMs(void) { return dgb_ticks_ms(); }
int DG_GetKey(int *pressed, unsigned char *key) { (void)pressed; (void)key; return 0; }
void DG_SetWindowTitle(const char *title) { (void)title; }

int main(int argc, char **argv)
{
    doomgeneric_Create(argc, argv);
    for (;;)
        doomgeneric_Tick();
    return 0;
}
