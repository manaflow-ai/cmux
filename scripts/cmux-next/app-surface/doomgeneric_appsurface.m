// doomgeneric app-surface backend: Doom drawing straight into the IOSurfaces a cmux app pane
// hands it (cmux-tui/crates/cmux-app-surface). GPL-2.0-or-later, as it links the engine.
//
// Two modes, one binary, the same drawing either way so the two paths compare:
//   pane    $CMUX_APP_SURFACE is set: connect to that pane. DG_ScreenBuffer points into the
//           pane's surface, so Doom's own palette conversion writes the pixels cmux shows; no
//           copy anywhere. Input comes back over the same connection.
//   window  otherwise: a plain NSWindow titled "Doom (app surface window)" whose layer shows the
//           same ring of IOSurfaces. This is what an ordinary app looks like to a capture path.
//
// Latency probe: F13 (key code 105, which Doom ignores) flips a 32x32 marker at the frame's
// bottom-left between black and white and redraws the last frame at once (I_FinishUpdate), so the
// pane can time key-sent to marker-seen without waiting for Doom's next 35 Hz tic.
//
// The pane counts frames; Doom's -timedemo prints its own gametics/realtics line.
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

#include "cmux_app_surface.h"
#include "doomgeneric.h"
#include "doomkeys.h"
#include "m_argv.h"

#define W DOOMGENERIC_RESX
#define H DOOMGENERIC_RESY
#define KEYQ 64
#define RING 3
#define PROBE_KEYCODE 105
#define MARKER 32

void I_FinishUpdate(void);
extern unsigned char *I_VideoBuffer;

static unsigned short keyq[KEYQ];
static unsigned kq_w, kq_r;
static CmuxAppSurface *pane;
static int pane_frame_open;
static uint32_t scratch[W * H];
static int marker_on, probe_pending, in_draw;

// window mode
static NSWindow *window;
static NSView *view;
static IOSurfaceRef ring[RING];
static int ring_next;

static void push_key(int pressed, unsigned char key)
{
    if (!key)
        return;
    keyq[kq_w] = (unsigned short)((pressed << 8) | key);
    kq_w = (kq_w + 1) % KEYQ;
}

static unsigned char map_keycode(unsigned kc)
{
    switch (kc)
    {
    case 123: return KEY_LEFTARROW;
    case 124: return KEY_RIGHTARROW;
    case 125: return KEY_DOWNARROW;
    case 126: return KEY_UPARROW;
    case 36: case 76: return KEY_ENTER;
    case 53: return KEY_ESCAPE;
    case 48: return KEY_TAB;
    case 49: return KEY_USE;
    case 51: return KEY_BACKSPACE;
    case 59: case 62: return KEY_FIRE;   // control
    case 56: case 60: return KEY_RSHIFT; // shift
    case 58: case 61: return KEY_RALT;   // option
    case 13: return KEY_UPARROW;         // w
    case 1: return KEY_DOWNARROW;        // s
    case 0: return KEY_STRAFE_L;         // a
    case 2: return KEY_STRAFE_R;         // d
    case 3: return KEY_FIRE;             // f
    case 14: return KEY_USE;             // e
    case 16: return 'y';
    case 45: return 'n';
    }
    return 0;
}

static void on_key(unsigned keycode, int down)
{
    if (keycode == PROBE_KEYCODE)
    {
        if (down)
        {
            marker_on = !marker_on;
            probe_pending = 1;
        }
        return;
    }
    push_key(down, map_keycode(keycode));
}

static void paint_marker(uint32_t *px, size_t stride_px)
{
    uint32_t c = marker_on ? 0xffffffffu : 0xff000000u;
    for (int y = H - MARKER; y < H; y++)
        for (int x = 0; x < MARKER; x++)
            px[y * stride_px + x] = c;
}

// Doom's palette conversion leaves alpha 0; the pane shows BGRA, so make it opaque.
static void make_opaque(uint32_t *px, size_t n)
{
    for (size_t i = 0; i < n; i++)
        px[i] |= 0xff000000u;
}

// ---- pane mode ------------------------------------------------------------------------------

static void pane_open_frame(void)
{
    CmuxAppSurfaceFrame f;
    int r = cmux_app_surface_begin_frame(pane, 0, &f);
    if (r == 0 && f.width == W && f.height == H && f.bytes_per_row == W * 4)
    {
        DG_ScreenBuffer = (pixel_t *)f.pixels;
        pane_frame_open = 1;
        return;
    }
    if (r == 0)
        cmux_app_surface_end_frame(pane);  // a size Doom can't draw at: hand it back
    if (r < 0)
        exit(0);
    DG_ScreenBuffer = (pixel_t *)scratch;  // every buffer on screen: draw this frame nowhere
    pane_frame_open = 0;
}

static void pane_pump(uint32_t wait_ms)
{
    CmuxAppSurfaceEvent e;
    while (cmux_app_surface_next_event(pane, wait_ms, &e))
    {
        wait_ms = 0;
        if (e.kind == CMUX_APP_SURFACE_EVENT_KEY)
            on_key(e.code, (int)e.down);
        else if (e.kind == CMUX_APP_SURFACE_EVENT_MOUSE_BUTTON && e.code == 0)
            push_key((int)e.down, KEY_FIRE);
        else if (e.kind == CMUX_APP_SURFACE_EVENT_RESIZE && !in_draw)
        {
            // New surfaces: the open one belongs to the old set.
            pane_open_frame();
        }
        else if (e.kind == CMUX_APP_SURFACE_EVENT_CLOSE)
            exit(0);
        if (probe_pending)
            break;
    }
}

// ---- window mode ----------------------------------------------------------------------------

@interface DoomView : NSView
@end
@implementation DoomView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)keyDown:(NSEvent *)e
{
    if (!e.isARepeat)
        on_key(e.keyCode, 1);
}
- (void)keyUp:(NSEvent *)e { on_key(e.keyCode, 0); }
- (void)flagsChanged:(NSEvent *)e
{
    NSEventModifierFlags f = e.modifierFlags;
    int down = 0;
    switch (e.keyCode)
    {
    case 59: case 62: down = !!(f & NSEventModifierFlagControl); break;
    case 56: case 60: down = !!(f & NSEventModifierFlagShift); break;
    case 58: case 61: down = !!(f & NSEventModifierFlagOption); break;
    default: return;
    }
    on_key(e.keyCode, down);
}
- (void)mouseDown:(NSEvent *)e { push_key(1, KEY_FIRE); }
- (void)mouseUp:(NSEvent *)e { push_key(0, KEY_FIRE); }
@end

@interface DoomDelegate : NSObject <NSWindowDelegate, NSApplicationDelegate>
@end
@implementation DoomDelegate
- (void)windowWillClose:(NSNotification *)n { exit(0); }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a { exit(0); }
@end
static DoomDelegate *delegate;

static void window_pump(NSDate *until)
{
    @autoreleasepool
    {
        NSEvent *ev;
        while ((ev = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES]))
        {
            [NSApp sendEvent:ev];
            until = nil;
            if (probe_pending)
                break;
        }
    }
}

static void window_open_frame(void)
{
    // Same rule as the pane: never the buffer just shown, never one the window server holds.
    for (int tries = 0; tries < RING; tries++)
    {
        IOSurfaceRef s = ring[ring_next];
        if (!IOSurfaceIsInUse(s))
        {
            IOSurfaceLock(s, 0, NULL);
            DG_ScreenBuffer = (pixel_t *)IOSurfaceGetBaseAddress(s);
            return;
        }
        ring_next = (ring_next + 1) % RING;
    }
    DG_ScreenBuffer = (pixel_t *)scratch;
}

static void window_init(void)
{
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    delegate = [DoomDelegate new];
    NSApp.delegate = delegate;
    [NSApp finishLaunching];
    NSDictionary *props = @{
        (id)kIOSurfaceWidth : @(W),
        (id)kIOSurfaceHeight : @(H),
        (id)kIOSurfaceBytesPerElement : @4,
        (id)kIOSurfaceBytesPerRow : @(W * 4),
        (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA'),
    };
    for (int i = 0; i < RING; i++)
        ring[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    NSRect r = NSMakeRect(0, 0, W, H);
    window = [[NSWindow alloc] initWithContentRect:r
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    window.title = @"Doom (app surface window)";
    window.delegate = delegate;
    view = [[DoomView alloc] initWithFrame:r];
    view.wantsLayer = YES;
    view.layer.contentsGravity = kCAGravityResize;
    view.layer.magnificationFilter = kCAFilterNearest;
    view.layer.opaque = YES;
    window.contentView = view;
    NSPoint origin = NSZeroPoint;
    const char *at = getenv("DOOM_WINDOW_ORIGIN");  // "x,y" in screen points, for the bench layout
    if (at && sscanf(at, "%lf,%lf", &origin.x, &origin.y) == 2)
        [window setFrameOrigin:origin];
    else
        [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    window_pump(nil);
    window_open_frame();
}

// ---- doomgeneric ----------------------------------------------------------------------------

void DG_Init(void)
{
    if (getenv(CMUX_APP_SURFACE_ENV))
    {
        pane = cmux_app_surface_connect(NULL, W, H, 0);
        if (!pane)
            fprintf(stderr, "doom-appsurface: no pane at $%s, opening a window\n", CMUX_APP_SURFACE_ENV);
    }
    if (pane)
        pane_open_frame();
    else
        window_init();
}

void DG_DrawFrame(void)
{
    in_draw = 1;
    uint32_t *px = (uint32_t *)DG_ScreenBuffer;
    // A probe frame that went nowhere (every buffer still on screen) stays pending and is drawn again.
    if (pane ? pane_frame_open : px != scratch)
        probe_pending = 0;
    make_opaque(px, (size_t)W * H);
    paint_marker(px, W);
    if (pane)
    {
        if (pane_frame_open && cmux_app_surface_end_frame(pane) < 0)
            exit(0);
        pane_open_frame();
        pane_pump(0);
    }
    else if (px != scratch)
    {
        IOSurfaceRef s = ring[ring_next];
        IOSurfaceUnlock(s, 0, NULL);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.layer.contents = (__bridge id)s;
        [CATransaction commit];
        [CATransaction flush];
        ring_next = (ring_next + 1) % RING;
        window_open_frame();
        window_pump(nil);
    }
    else
    {
        window_open_frame();
        window_pump(nil);
    }
    in_draw = 0;
}

void DG_SleepMs(uint32_t ms)
{
    uint64_t end = cmux_app_surface_now_ns() + (uint64_t)ms * 1000000ull;
    for (;;)
    {
        if (probe_pending && I_VideoBuffer)
        {
            if (pane && !pane_frame_open)
                pane_open_frame();  // a buffer may have come off screen since
            else if (!pane && DG_ScreenBuffer == (pixel_t *)scratch)
                window_open_frame();
            I_FinishUpdate();  // the last frame again, with the marker flipped
        }
        uint64_t now = cmux_app_surface_now_ns();
        if (now >= end)
            return;
        uint32_t left = (uint32_t)((end - now + 999999ull) / 1000000ull);
        if (probe_pending && left > 1)
            left = 1;  // retry the probe frame within a millisecond
        if (pane)
            pane_pump(left);
        else
            window_pump([NSDate dateWithTimeIntervalSinceNow:left / 1000.0]);
        if (!probe_pending && cmux_app_surface_now_ns() >= end)
            return;
    }
}

uint32_t DG_GetTicksMs(void)
{
    static uint64_t base;
    uint64_t now = cmux_app_surface_now_ns();
    if (!base)
        base = now;
    // +1 so Doom's I_GetTime never sees a base time of 0 on the first call.
    return (uint32_t)((now - base) / 1000000ull) + 1;
}

int DG_GetKey(int *pressed, unsigned char *key)
{
    if (kq_r == kq_w)
        return 0;
    unsigned short k = keyq[kq_r];
    kq_r = (kq_r + 1) % KEYQ;
    *pressed = k >> 8;
    *key = k & 0xff;
    return 1;
}

void DG_SetWindowTitle(const char *title) { (void)title; }

int main(int argc, char **argv)
{
    @autoreleasepool
    {
        doomgeneric_Create(argc, argv);
    }
    for (;;)
    {
        @autoreleasepool
        {
            doomgeneric_Tick();
        }
    }
    return 0;
}
