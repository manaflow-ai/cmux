/* cmux app surface: draw straight into the IOSurfaces a cmux app pane hands you.
 *
 * cmux makes the surfaces (BGRA, rows packed: bytes_per_row == width * 4), the app draws into
 * them, cmux shows them with no copy and no capture. Four messages: surface handoff, resize (a new
 * surface generation), frame ready, input back. Rust: cmux-tui/crates/cmux-app-surface.
 *
 *   CmuxAppSurface *s = cmux_app_surface_connect(NULL, 640, 400, 0);  // NULL: $CMUX_APP_SURFACE
 *   if (!s) { ...no pane waiting: open your own window... }
 *   for (;;) {
 *     CmuxAppSurfaceEvent e;
 *     while (cmux_app_surface_next_event(s, 0, &e)) { ...keys, mouse, resize, close... }
 *     CmuxAppSurfaceFrame f;
 *     if (cmux_app_surface_begin_frame(s, 0, &f) == 0) { draw(f.pixels, f.bytes_per_row); cmux_app_surface_end_frame(s); }
 *   }
 */
#ifndef CMUX_APP_SURFACE_H
#define CMUX_APP_SURFACE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CMUX_APP_SURFACE_ENV "CMUX_APP_SURFACE"

/* cmux_app_surface_connect flags */
#define CMUX_APP_SURFACE_RESIZABLE 1u /* draw at the pane's pixel size; else cmux scales yours */

/* cmux_app_surface_begin_frame flags */
#define CMUX_APP_SURFACE_GPU 1u /* render into iosurface on the GPU; pixels is NULL, no CPU lock */

/* CmuxAppSurfaceEvent.kind */
#define CMUX_APP_SURFACE_EVENT_KEY 1u          /* code: macOS virtual key code; down */
#define CMUX_APP_SURFACE_EVENT_MOUSE_MOVE 2u   /* x, y: surface pixels, top-left origin */
#define CMUX_APP_SURFACE_EVENT_MOUSE_BUTTON 3u /* code: 0 left 1 right 2 other; down; x, y */
#define CMUX_APP_SURFACE_EVENT_SCROLL 4u       /* x, y: deltas */
#define CMUX_APP_SURFACE_EVENT_RESIZE 5u       /* x, y: new surface width, height */
#define CMUX_APP_SURFACE_EVENT_CLOSE 6u        /* the pane closed: exit */
#define CMUX_APP_SURFACE_EVENT_FOCUS 7u        /* down: 1 focused, 0 not */

typedef struct CmuxAppSurface CmuxAppSurface;
typedef struct CmuxAppSurfaceHost CmuxAppSurfaceHost;

typedef struct {
  uint32_t kind;
  uint32_t code;
  uint32_t down;
  uint32_t modifiers; /* NSEvent.ModifierFlags device-independent bits */
  float x;
  float y;
  uint64_t sent_at; /* cmux_app_surface_now_ns() when cmux sent it */
} CmuxAppSurfaceEvent;

typedef struct {
  void *pixels; /* BGRA, locked for CPU writes until end_frame; NULL with CMUX_APP_SURFACE_GPU */
  size_t bytes_per_row;
  uint32_t width;
  uint32_t height;
  uint32_t index;
  uint32_t generation;
  void *iosurface; /* IOSurfaceRef, borrowed */
} CmuxAppSurfaceFrame;

typedef struct {
  uint32_t kind; /* 1 connected, 2 frame, 3 disconnected */
  uint32_t generation;
  uint32_t index;
  uint32_t width;
  uint32_t height;
  uint32_t pid;
  uint64_t seq;
  uint64_t drawn_at;
  uint64_t received_at;
} CmuxAppSurfaceHostEvent;

/* App side. */
CmuxAppSurface *cmux_app_surface_connect(const char *service, uint32_t width, uint32_t height, uint32_t flags);
int cmux_app_surface_begin_frame(CmuxAppSurface *app, uint32_t flags, CmuxAppSurfaceFrame *out); /* 0 ok, 1 busy: skip, -1 gone */
int cmux_app_surface_end_frame(CmuxAppSurface *app);                                             /* 0 ok, -1 gone */
int cmux_app_surface_next_event(CmuxAppSurface *app, uint32_t timeout_ms, CmuxAppSurfaceEvent *out); /* 1 event, 0 none */
uint64_t cmux_app_surface_now_ns(void);
void cmux_app_surface_close(CmuxAppSurface *app);

/* Pane side (cmux). */
CmuxAppSurfaceHost *cmux_app_surface_host_new(uint32_t pane_width, uint32_t pane_height, uint32_t buffers);
const char *cmux_app_surface_host_service(const CmuxAppSurfaceHost *host);
int cmux_app_surface_host_poll(const CmuxAppSurfaceHost *host, uint32_t timeout_ms, CmuxAppSurfaceHostEvent *out);
void *cmux_app_surface_host_copy_buffer(const CmuxAppSurfaceHost *host, uint32_t generation, uint32_t index); /* +1, CFRelease */
int64_t cmux_app_surface_host_resize(const CmuxAppSurfaceHost *host, uint32_t width, uint32_t height);
int cmux_app_surface_host_send(const CmuxAppSurfaceHost *host, const CmuxAppSurfaceEvent *event);
void cmux_app_surface_host_free(CmuxAppSurfaceHost *host);

#ifdef __cplusplus
}
#endif

#endif
