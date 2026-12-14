#include <string.h>
// doomgeneric port for plain emscripten (no SDL): canvas 2D + DOM keyboard.
#include "doomkeys.h"
#include "doomgeneric.h"
#include <emscripten.h>
#include <stdint.h>
#include <stdlib.h>

static uint32_t *rgba;
static uint32_t frames;

EM_JS(void, js_init, (int w, int h), {
  var c = Module.canvas;
  c.width = w; c.height = h;
  Module.__ctx = c.getContext("2d", {alpha: false});
  Module.__img = Module.__ctx.createImageData(w, h);
  Module.__keys = [];
  Module.__w = w; Module.__h = h;
  window.__frames = 0;
});

EM_JS(void, js_present, (void *p, int n), {
  var img = Module.__img;
  img.data.set(HEAPU8.subarray(p, p + n));
  Module.__ctx.putImageData(img, 0, 0);
  window.__frames = (window.__frames | 0) + 1;
});

EM_JS(int, js_getkey, (int *pressed, int *key), {
  var q = Module.__keys;
  if (!q || !q.length) return 0;
  var k = q.shift();
  HEAP32[pressed >> 2] = k >> 8;
  HEAP32[key >> 2] = k & 255;
  return 1;
});

void DG_Init() {
  rgba = malloc(DOOMGENERIC_RESX * DOOMGENERIC_RESY * 4);
  js_init(DOOMGENERIC_RESX, DOOMGENERIC_RESY);
}

void DG_DrawFrame() {
  int n = DOOMGENERIC_RESX * DOOMGENERIC_RESY;
  for (int i = 0; i < n; i++) {
    uint32_t p = DG_ScreenBuffer[i];  // 0x00RRGGBB
    rgba[i] = 0xff000000u | ((p & 0xff) << 16) | (p & 0xff00) | ((p >> 16) & 0xff);
  }
  js_present(rgba, n * 4);
  frames++;
}

// Doom spins on this while waiting for the next 35 Hz tic; just return.
void DG_SleepMs(uint32_t ms) { (void)ms; }

uint32_t DG_GetTicksMs() { return (uint32_t)emscripten_get_now(); }

int DG_GetKey(int *pressed, unsigned char *doomKey) {
  int p, k;
  if (!js_getkey(&p, &k)) return 0;
  *pressed = p;
  *doomKey = (unsigned char)k;
  return 1;
}

void DG_SetWindowTitle(const char *title) { (void)title; }

// Called by the timedemo patch in g_game.c.
EM_JS(void, js_timedemo_done, (int gametics, int realtics, double ms), {
  var fps = realtics > 0 ? gametics * 35 / realtics : 0;
  window.__timedemo = {fps: fps, gametics: gametics, realtics: realtics, ms: ms,
                       fps_ms: ms > 0 ? gametics * 1000 / ms : 0};
  document.title = "TIMEDEMO fps=" + fps.toFixed(2) + " gametics=" + gametics + " realtics=" + realtics;
});
void DG_TimedemoDone(int gametics, int realtics, int ms) {
  emscripten_cancel_main_loop();
  js_timedemo_done(gametics, realtics, (double)ms);
}

static void tick(void) { doomgeneric_Tick(); }

int main(int argc, char **argv) {
  doomgeneric_Create(argc, argv);
  int timedemo = 0;
  for (int i = 1; i < argc; i++) if (!strcmp(argv[i], "-timedemo")) timedemo = 1;
  emscripten_set_main_loop(tick, 0, 0);
  // timedemo: run flat out (not rAF/vsync-limited)
  if (timedemo) emscripten_set_main_loop_timing(EM_TIMING_SETIMMEDIATE, 1);
  return 0;
}
