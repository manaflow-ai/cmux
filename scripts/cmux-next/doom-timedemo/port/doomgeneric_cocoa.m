// doomgeneric Cocoa backend: a real NSWindow app, no SDL. GPL-2.0.
//
// Opens a 640x400 window titled "Doom (Freedoom)" (title is fixed so a
// ScreenCaptureKit filter can find it), blits DG_ScreenBuffer into a
// layer-backed NSView as a CGImage, and maps keyDown/keyUp/flagsChanged to
// doom keys. Doom drives the loop; events are pumped from DG_DrawFrame and
// DG_SleepMs, so -timedemo runs as fast as real drawing allows.
//
// Options: -fps, -fpsfile PATH (see dg_bench.h), -scale N (window scale, 1-4),
// -ontop (a floating window, for benches), -cacontext PATH: also put every
// frame in a CAContext of its own and write that context's id to PATH, so another process can show the frames with
// CALayerHost (the app pane's layer-host route, no capture). Private
// QuartzCore API, looked up at run time: without it the flag does nothing.
// The latency probe: F13 flips a 32x32 marker in the frame's top-left corner
// (drawn only once F13 was pressed) and draws at once, so a harness can time key to pixel without waiting for
// Doom's next tic.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>

#include "doomgeneric.h"
#include "doomkeys.h"
#include "dg_bench.h"
#include "m_argv.h"

#define W DOOMGENERIC_RESX
#define H DOOMGENERIC_RESY
#define KEYQ 64

static unsigned short keyq[KEYQ];
static unsigned kq_w, kq_r;
static NSWindow *window;
static NSView *view;
static CGColorSpaceRef colorspace;
static CALayer *export_layer;     // root of the exported CAContext, or nil
static id export_context;         // CAContext, kept alive for the process
static int probe_used;            // F13 pressed: the marker is drawn
static int probe_marker;          // the marker is white when 1, else black

#define PROBE_KEYCODE 105         // F13
#define PROBE_SIZE 32

extern uint32_t CGSMainConnectionID(void) __attribute__((weak_import));

// Makes a CAContext on this process's window server connection, roots it at a
// fresh layer and writes its id to path. Returns NO when the private API is
// missing; the window draws as before either way.
static BOOL export_cacontext(const char *path, CGSize size)
{
    Class ctxClass = NSClassFromString(@"CAContext");
    SEL make = NSSelectorFromString(@"contextWithCGSConnection:options:");
    if (!ctxClass || !CGSMainConnectionID || ![ctxClass respondsToSelector:make])
        return NO;
    id ctx = ((id (*)(id, SEL, uint32_t, id))objc_msgSend)(ctxClass, make, CGSMainConnectionID(), @{});
    SEL setLayer = NSSelectorFromString(@"setLayer:");
    SEL contextId = NSSelectorFromString(@"contextId");
    if (!ctx || ![ctx respondsToSelector:setLayer] || ![ctx respondsToSelector:contextId])
        return NO;
    CALayer *root = [CALayer layer];
    root.frame = CGRectMake(0, 0, size.width, size.height);
    root.contentsGravity = kCAGravityResize;
    root.magnificationFilter = kCAFilterNearest;
    root.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ((void (*)(id, SEL, id))objc_msgSend)(ctx, setLayer, root);
    [CATransaction commit];
    [CATransaction flush];
    uint32_t cid = ((uint32_t (*)(id, SEL))objc_msgSend)(ctx, contextId);
    if (!cid)
        return NO;
    FILE *f = fopen(path, "w");
    if (!f)
        return NO;
    fprintf(f, "%u %d %d\n", cid, (int)size.width, (int)size.height);
    fclose(f);
    export_context = ctx;
    export_layer = root;
    return YES;
}

static void push_key(int pressed, unsigned char key)
{
    if (!key)
        return;
    keyq[kq_w] = (unsigned short)((pressed << 8) | key);
    kq_w = (kq_w + 1) % KEYQ;
}

static unsigned char map_keycode(unsigned short kc, NSString *chars)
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
    case 117: return KEY_DEL;
    case 115: return KEY_HOME;
    case 119: return KEY_END;
    case 116: return KEY_PGUP;
    case 121: return KEY_PGDN;
    case 122: return KEY_F1;
    case 120: return KEY_F2;
    case 99: return KEY_F3;
    case 118: return KEY_F4;
    case 96: return KEY_F5;
    case 97: return KEY_F6;
    case 98: return KEY_F7;
    case 100: return KEY_F8;
    case 101: return KEY_F9;
    case 109: return KEY_F10;
    case 103: return KEY_F11;
    case 111: return KEY_F12;
    case 24: return KEY_EQUALS;
    case 27: return KEY_MINUS;
    }
    if (chars.length > 0)
    {
        unichar c = [chars characterAtIndex:0];
        if (c >= 'A' && c <= 'Z')
            c = c - 'A' + 'a';
        if (c >= 32 && c < 127)
            return (unsigned char)c;
    }
    return 0;
}

@interface DoomView : NSView
@end

@implementation DoomView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)keyDown:(NSEvent *)e
{
    if (e.isARepeat)
        return;
    if ((e.modifierFlags & NSEventModifierFlagCommand) &&
        [e.charactersIgnoringModifiers isEqualToString:@"q"])
        exit(0);
    push_key(1, map_keycode(e.keyCode, e.charactersIgnoringModifiers));
}
- (void)keyUp:(NSEvent *)e
{
    push_key(0, map_keycode(e.keyCode, e.charactersIgnoringModifiers));
}
- (void)flagsChanged:(NSEvent *)e
{
    NSEventModifierFlags f = e.modifierFlags;
    switch (e.keyCode)
    {
    case 59: case 62: push_key(!!(f & NSEventModifierFlagControl), KEY_FIRE); break;
    case 56: case 60: push_key(!!(f & NSEventModifierFlagShift), KEY_RSHIFT); break;
    case 58: case 61: push_key(!!(f & NSEventModifierFlagOption), KEY_RALT); break;
    }
}
- (void)mouseDown:(NSEvent *)e { push_key(1, KEY_FIRE); }
- (void)mouseUp:(NSEvent *)e { push_key(0, KEY_FIRE); }
@end

@interface DoomDelegate : NSObject <NSWindowDelegate, NSApplicationDelegate>
@end
@implementation DoomDelegate
- (void)windowWillClose:(NSNotification *)n { exit(0); }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a
{
    exit(0);
}
@end
static DoomDelegate *delegate;

static void blit(void);

static void pump_events(NSDate *until)
{
    @autoreleasepool
    {
        NSEvent *ev;
        while ((ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                        untilDate:until
                                           inMode:NSDefaultRunLoopMode
                                          dequeue:YES]))
        {
            if (ev.type == NSEventTypeKeyDown && ev.keyCode == PROBE_KEYCODE)
            {
                // Taken here, not in the view: an app driven in the
                // background has no key window to route keyDown to.
                probe_used = 1;
                probe_marker = !probe_marker;
                blit();
                until = nil;
                continue;
            }
            if (ev.type == NSEventTypeKeyUp && ev.keyCode == PROBE_KEYCODE)
            {
                until = nil;
                continue;
            }
            [NSApp sendEvent:ev];
            until = nil;   // after the first event, drain without waiting
        }
    }
}

static void build_menu(void)
{
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [bar addItem:appItem];
    NSMenu *appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"Quit Doom"
                       action:@selector(terminate:)
                keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    NSApp.mainMenu = bar;
}

void DG_Init(void)
{
    int p, scale = 1;
    dgb_init("window");
    p = M_CheckParmWithArgs("-scale", 1);
    if (p > 0)
        scale = atoi(myargv[p + 1]);
    if (scale < 1 || scale > 4)
        scale = 1;

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    delegate = [DoomDelegate new];
    NSApp.delegate = delegate;
    build_menu();
    [NSApp finishLaunching];

    colorspace = CGColorSpaceCreateDeviceRGB();
    NSRect r = NSMakeRect(0, 0, W * scale, H * scale);
    window = [[NSWindow alloc]
        initWithContentRect:r
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable |
                            NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"Doom (Freedoom)";
    window.delegate = delegate;
    window.contentAspectRatio = NSMakeSize(W, H);
    view = [[DoomView alloc] initWithFrame:r];
    view.wantsLayer = YES;
    view.layer.contentsGravity = kCAGravityResize;
    view.layer.magnificationFilter = kCAFilterNearest;
    view.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    window.contentView = view;
    [window center];
    if (M_CheckParm("-ontop") > 0)
        window.level = NSFloatingWindowLevel;
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    p = M_CheckParmWithArgs("-cacontext", 1);
    if (p > 0 && !export_cacontext(myargv[p + 1], r.size))
        fprintf(stderr, "doom: -cacontext: CAContext is not available; window only\n");
    pump_events(nil);
}

// Puts DG_ScreenBuffer (with the probe marker) on the window's layer and, with
// -cacontext, on the exported layer, in one transaction.
static void blit(void)
{
    @autoreleasepool
    {
        CFMutableDataRef data = CFDataCreateMutable(NULL, W * H * 4);
        CFDataAppendBytes(data, (const UInt8 *)DG_ScreenBuffer, W * H * 4);
        uint32_t *px = (uint32_t *)CFDataGetMutableBytePtr(data);
        uint32_t mark = probe_marker ? 0xffffffffu : 0xff000000u;
        for (int y = 0; probe_used && y < PROBE_SIZE && y < H; y++)
            for (int x = 0; x < PROBE_SIZE && x < W; x++)
                px[y * W + x] = mark;
        CGDataProviderRef prov = CGDataProviderCreateWithCFData(data);
        CGImageRef img = CGImageCreate(
            W, H, 8, 32, W * 4, colorspace,
            kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, prov,
            NULL, false, kCGRenderingIntentDefault);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.layer.contents = (__bridge id)img;
        export_layer.contents = (__bridge id)img;
        [CATransaction commit];
        [CATransaction flush];
        CGImageRelease(img);
        CGDataProviderRelease(prov);
        CFRelease(data);
    }
}

void DG_DrawFrame(void)
{
    blit();
    dgb_frame();
    pump_events(nil);
}

void DG_SleepMs(uint32_t ms)
{
    pump_events([NSDate dateWithTimeIntervalSinceNow:ms / 1000.0]);
}

uint32_t DG_GetTicksMs(void) { return dgb_ticks_ms(); }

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

void DG_SetWindowTitle(const char *title)
{
    (void)title;   // keep "Doom (Freedoom)" stable for capture filters
}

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
