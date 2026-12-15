// doomgeneric Cocoa backend: a real NSWindow app, no SDL. GPL-2.0.
//
// Opens a 640x400 window titled "Doom (Freedoom)" (title is fixed so a
// ScreenCaptureKit filter can find it), blits DG_ScreenBuffer into a
// layer-backed NSView as a CGImage, and maps keyDown/keyUp/flagsChanged to
// doom keys. Doom drives the loop; events are pumped from DG_DrawFrame and
// DG_SleepMs, so -timedemo runs as fast as real drawing allows.
//
// Options: -fps, -fpsfile PATH (see dg_bench.h), -scale N (window scale, 1-4),
// -latencyprobe: a photodiode for scripts/cmux-next/app-pane-latency.py. The game is not
// drawn; the window is black, and every key press flips it between black and white from the
// key event itself (CATransaction flush), so the time from a key to a changed pixel is the
// path's alone, not Doom's 35 Hz tics.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>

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
static int latency_probe;
static int probe_white;

static void probe_flip(void)
{
    probe_white = !probe_white;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    view.layer.contents = nil;
    view.layer.backgroundColor = CGColorGetConstantColor(probe_white ? kCGColorWhite : kCGColorBlack);
    [CATransaction commit];
    [CATransaction flush];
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
    if (latency_probe)
    {
        probe_flip();
        return;
    }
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
            // Keys posted to this process while it runs in the background (an app pane drives it so,
            // CGEventPostToPid) find no key window to route keyDown to: hand them to the view here.
            if ((ev.type == NSEventTypeKeyDown || ev.type == NSEventTypeKeyUp) && NSApp.keyWindow == nil && view)
            {
                if (ev.type == NSEventTypeKeyDown)
                    [view keyDown:ev];
                else
                    [view keyUp:ev];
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
    latency_probe = M_CheckParm("-latencyprobe") > 0;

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
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    pump_events(nil);
}

void DG_DrawFrame(void)
{
    if (latency_probe)
    {
        dgb_frame();
        pump_events([NSDate dateWithTimeIntervalSinceNow:0.002]);
        return;
    }
    @autoreleasepool
    {
        CFDataRef data = CFDataCreate(NULL, (const UInt8 *)DG_ScreenBuffer,
                                      W * H * 4);
        CGDataProviderRef prov = CGDataProviderCreateWithCFData(data);
        CGImageRef img = CGImageCreate(
            W, H, 8, 32, W * 4, colorspace,
            kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, prov,
            NULL, false, kCGRenderingIntentDefault);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.layer.contents = (__bridge id)img;
        [CATransaction commit];
        [CATransaction flush];
        CGImageRelease(img);
        CGDataProviderRelease(prov);
        CFRelease(data);
    }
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
