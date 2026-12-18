// app-surface-pane: a stand-in for the cmux app pane that measures app pane option 3 (the app
// draws into surfaces cmux hands it) against option 1 (capture the app's window with
// ScreenCaptureKit). The real pane is Swift (CmuxNextMacScreen, #84082); this harness drives the
// same Rust host (cmux_app_surface_host_*) the pane will, and the same SCK window capture.
//
//   app-surface-pane --doom DOOM --iwad WAD --mode surface|capture|both
//                    [--seconds S] [--latency N] [--timedemo] [--record OUT.mov] [--json OUT.json]
//
// surface: Doom gets $CMUX_APP_SURFACE and draws into our IOSurfaces; we set each one as the pane
//          layer's contents. capture: Doom opens its own window; an SCStream of that window feeds the
//          pane layer (the zero-copy capture path: the sample's IOSurface goes straight to the layer).
// --latency N: N F13 presses (Doom flips a marker in the frame's bottom-left); key sent to the
//          marker reaching the pane, in ms. --timedemo: Doom plays demo1 uncapped; frames/s from its
//          own gametics/realtics line. --record: an SCStream of this window at 120 frames/s to H.264.
// GPL-2.0-or-later (ships with the Doom port it drives).
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <spawn.h>
#include <sys/resource.h>
#include <sys/wait.h>

#include "cmux_app_surface.h"

extern char **environ;

#define DOOM_W 640
#define DOOM_H 400
#define PROBE_KEYCODE 105
#define MARKER_AT 16  // points from the frame's bottom-left, inside Doom's 32x32 marker

static double ms_since(uint64_t start_ns) { return (cmux_app_surface_now_ns() - start_ns) / 1e6; }

static int marker_in(IOSurfaceRef s, size_t x, size_t y_from_bottom)
{
    IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), bpr = IOSurfaceGetBytesPerRow(s);
    int on = -1;
    if (x < w && y_from_bottom < h)
    {
        const uint8_t *p = (const uint8_t *)IOSurfaceGetBaseAddress(s) + (h - 1 - y_from_bottom) * bpr + x * 4;
        int lum = (p[0] + p[1] + p[2]) / 3;
        on = lum > 160 ? 1 : (lum < 60 ? 0 : -1);
    }
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    return on;
}

// ---- one pane -------------------------------------------------------------------------------

@interface Pane : NSObject
@property(nonatomic) CALayer *layer;
@property(nonatomic) CATextLayer *label;
@property(nonatomic, copy) NSString *name;
@property(atomic) pid_t pid;
@property(atomic) uint64_t frames;
@property(atomic) int marker;
@property(atomic) int expect;  // -1 none, else the marker state a probe waits for
@property(atomic) uint64_t seenAt;
@property(nonatomic) dispatch_semaphore_t probe;
@property(nonatomic, copy) NSString *doomLog;
@property(atomic) int glassExpect;  // the marker state the display observer waits for, -1 none
@property(atomic) uint64_t glassSeenAt;
@property(nonatomic) dispatch_semaphore_t glassProbe;
@property(atomic) CGPoint markerOnScreen;  // top-left-origin global points, set once laid out
@property(atomic) CGSize contentSize;      // what the pane layer shows, in its own pixels
- (BOOL)startDoom:(NSString *)doom args:(NSArray<NSString *> *)args;
- (void)sendKey:(unsigned)code down:(BOOL)down;
- (void)show:(IOSurfaceRef)surface marker:(int)marker;
@end

@implementation Pane
- (instancetype)init
{
    if ((self = [super init]))
    {
        _expect = -1;
        _marker = -1;
        _glassExpect = -1;
        _probe = dispatch_semaphore_create(0);
        _glassProbe = dispatch_semaphore_create(0);
        _contentSize = CGSizeMake(DOOM_W, DOOM_H);
    }
    return self;
}

- (NSDictionary<NSString *, NSString *> *)extraEnv { return @{}; }

- (BOOL)startDoom:(NSString *)doom args:(NSArray<NSString *> *)args
{
    NSMutableArray<NSString *> *env = [NSMutableArray array];
    NSDictionary *extra = [self extraEnv];
    for (char **e = environ; *e; e++)
    {
        NSString *kv = @(*e);
        NSString *key = [kv componentsSeparatedByString:@"="].firstObject;
        if (!extra[key] && ![key isEqualToString:@CMUX_APP_SURFACE_ENV])
            [env addObject:kv];
    }
    for (NSString *k in extra)
        [env addObject:[NSString stringWithFormat:@"%@=%@", k, extra[k]]];
    NSMutableArray<NSString *> *argv = [NSMutableArray arrayWithObject:doom];
    [argv addObjectsFromArray:args];
    char **cargv = calloc(argv.count + 1, sizeof(char *));
    char **cenv = calloc(env.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < argv.count; i++)
        cargv[i] = strdup(argv[i].UTF8String);
    for (NSUInteger i = 0; i < env.count; i++)
        cenv[i] = strdup(env[i].UTF8String);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    if (self.doomLog)
    {
        posix_spawn_file_actions_addopen(&fa, 1, self.doomLog.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        posix_spawn_file_actions_adddup2(&fa, 1, 2);
    }
    pid_t pid = 0;
    int rc = posix_spawn(&pid, cargv[0], &fa, NULL, cargv, cenv);
    posix_spawn_file_actions_destroy(&fa);
    self.pid = rc == 0 ? pid : 0;
    return rc == 0;
}

- (void)sendKey:(unsigned)code down:(BOOL)down {}

- (void)show:(IOSurfaceRef)surface marker:(int)marker
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contents = (__bridge id)surface;
    [CATransaction commit];
    [CATransaction flush];
    self.frames++;
    if (marker >= 0)
    {
        self.marker = marker;
        if (self.expect >= 0 && marker == self.expect)
        {
            self.expect = -1;
            self.seenAt = cmux_app_surface_now_ns();
            dispatch_semaphore_signal(self.probe);
        }
    }
}
@end

// Option 3: the app draws into our surfaces.
@interface SurfacePane : Pane
@property(nonatomic) CmuxAppSurfaceHost *host;
@end

@implementation SurfacePane
- (instancetype)init
{
    if ((self = [super init]))
    {
        self.name = @"app surface";
        _host = cmux_app_surface_host_new(DOOM_W, DOOM_H, 4);
        CmuxAppSurfaceHost *host = _host;
        __weak SurfacePane *weak = self;
        [NSThread detachNewThreadWithBlock:^{
            for (;;)
            {
                CmuxAppSurfaceHostEvent e;
                int r = cmux_app_surface_host_poll(host, 500, &e);
                SurfacePane *me = weak;
                if (!me || r < 0)
                    return;
                if (r == 0 || e.kind != 2)
                    continue;
                IOSurfaceRef s = cmux_app_surface_host_copy_buffer(host, e.generation, e.index);
                if (!s)
                    continue;
                int marker = marker_in(s, MARKER_AT, MARKER_AT);
                [me show:s marker:marker];
                CFRelease(s);
            }
        }];
    }
    return self;
}
- (NSDictionary<NSString *, NSString *> *)extraEnv
{
    return @{@CMUX_APP_SURFACE_ENV : @(cmux_app_surface_host_service(self.host))};
}
- (void)sendKey:(unsigned)code down:(BOOL)down
{
    CmuxAppSurfaceEvent e = {.kind = CMUX_APP_SURFACE_EVENT_KEY, .code = code, .down = down ? 1 : 0};
    cmux_app_surface_host_send(self.host, &e);
}
@end

// Option 1: capture the app's own window.
@interface CapturePane : Pane <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) SCStream *stream;
@property(nonatomic) dispatch_queue_t queue;
@property(nonatomic) CGPoint origin;
@property(nonatomic) double scale;
@property(nonatomic, copy) NSString *error;
@end

@implementation CapturePane
- (instancetype)init
{
    if ((self = [super init]))
    {
        self.name = @"window capture";
        _queue = dispatch_queue_create("capture", DISPATCH_QUEUE_SERIAL);
        _scale = 1;
    }
    return self;
}
- (NSDictionary<NSString *, NSString *> *)extraEnv
{
    return @{@"DOOM_WINDOW_ORIGIN" : [NSString stringWithFormat:@"%.0f,%.0f", self.origin.x, self.origin.y]};
}
- (BOOL)attach
{
    for (int tries = 0; tries < 50; tries++)
    {
        __block SCWindow *found = nil;
        __block BOOL done = NO;
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                                   onScreenWindowsOnly:YES
                                                     completionHandler:^(SCShareableContent *c, NSError *err) {
                                                         if (err)
                                                             self.error = err.localizedDescription;
                                                         for (SCWindow *w in c.windows)
                                                             if (w.owningApplication.processID == self.pid &&
                                                                 [w.title hasPrefix:@"Doom"])
                                                                 found = w;
                                                         done = YES;
                                                     }];
        while (!done)
            [NSThread sleepForTimeInterval:0.01];
        if (found)
        {
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:found];
            SCStreamConfiguration *cfg = [SCStreamConfiguration new];
            double sc = filter.pointPixelScale > 0 ? filter.pointPixelScale : 1;
            self.scale = sc;
            cfg.width = (size_t)(found.frame.size.width * sc);
            cfg.height = (size_t)(found.frame.size.height * sc);
            self.contentSize = found.frame.size;
            cfg.pixelFormat = 'BGRA';
            cfg.minimumFrameInterval = CMTimeMake(1, 120);
            cfg.queueDepth = 5;
            cfg.showsCursor = NO;
            if (@available(macOS 14.0, *))
                cfg.ignoreShadowsSingleWindow = YES;
            self.stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
            NSError *err = nil;
            [self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.queue error:&err];
            __block BOOL started = NO;
            done = NO;
            [self.stream startCaptureWithCompletionHandler:^(NSError *e) {
                if (e)
                    self.error = e.localizedDescription;
                started = e == nil;
                done = YES;
            }];
            while (!done)
                [NSThread sleepForTimeInterval:0.01];
            return started;
        }
        [NSThread sleepForTimeInterval:0.2];
    }
    if (!self.error)
        self.error = @"Doom's window never showed up in SCShareableContent";
    return NO;
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sb))
        return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (atts && CFArrayGetCount(atts) > 0)
    {
        NSDictionary *a = (__bridge NSDictionary *)CFArrayGetValueAtIndex(atts, 0);
        NSNumber *status = a[SCStreamFrameInfoStatus];
        if (status && status.integerValue != SCFrameStatusComplete)
            return;
    }
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    IOSurfaceRef s = pb ? CVPixelBufferGetIOSurface(pb) : NULL;
    if (!s)
        return;
    size_t at = (size_t)(MARKER_AT * self.scale);
    [self show:s marker:marker_in(s, at, at)];
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error { self.error = error.localizedDescription; }
- (void)sendKey:(unsigned)code down:(BOOL)down
{
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)code, down);
    CGEventPostToPid(self.pid, ev);
    CFRelease(ev);
}
@end

// ---- recording ------------------------------------------------------------------------------

@interface Recorder : NSObject <SCStreamOutput>
@property(nonatomic) SCStream *stream;
@property(nonatomic) AVAssetWriter *writer;
@property(nonatomic) AVAssetWriterInput *input;
@property(atomic) BOOL started;
@property(atomic) uint64_t frames;
@property(nonatomic, copy) NSString *error;
@end

@implementation Recorder
- (BOOL)startWindow:(NSWindow *)window path:(NSString *)path
{
    __block SCWindow *found = nil;
    __block BOOL done = NO;
    CGWindowID wid = (CGWindowID)window.windowNumber;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *c, NSError *err) {
                                                     for (SCWindow *w in c.windows)
                                                         if (w.windowID == wid)
                                                             found = w;
                                                     if (err)
                                                         self.error = err.localizedDescription;
                                                     done = YES;
                                                 }];
    while (!done)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    if (!found)
    {
        if (!self.error)
            self.error = @"own window not in SCShareableContent";
        return NO;
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:found];
    double sc = filter.pointPixelScale > 0 ? filter.pointPixelScale : 1;
    size_t w = ((size_t)(found.frame.size.width * sc)) & ~1ul, h = ((size_t)(found.frame.size.height * sc)) & ~1ul;
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.width = w;
    cfg.height = h;
    cfg.pixelFormat = 'BGRA';
    cfg.minimumFrameInterval = CMTimeMake(1, 120);
    cfg.queueDepth = 8;
    cfg.showsCursor = NO;
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSError *err = nil;
    self.writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:&err];
    self.input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                    outputSettings:@{
                                                        AVVideoCodecKey : AVVideoCodecTypeH264,
                                                        AVVideoWidthKey : @(w),
                                                        AVVideoHeightKey : @(h),
                                                        AVVideoCompressionPropertiesKey : @{
                                                            AVVideoAverageBitRateKey : @(20000000),
                                                            AVVideoExpectedSourceFrameRateKey : @120,
                                                        },
                                                    }];
    self.input.expectsMediaDataInRealTime = YES;
    [self.writer addInput:self.input];
    self.stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
    [self.stream addStreamOutput:self
                            type:SCStreamOutputTypeScreen
              sampleHandlerQueue:dispatch_queue_create("record", DISPATCH_QUEUE_SERIAL)
                           error:&err];
    done = NO;
    __block BOOL ok = NO;
    [self.stream startCaptureWithCompletionHandler:^(NSError *e) {
        if (e)
            self.error = e.localizedDescription;
        ok = e == nil;
        done = YES;
    }];
    while (!done)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return ok;
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferGetImageBuffer(sb))
        return;
    if (!self.started)
    {
        [self.writer startWriting];
        [self.writer startSessionAtSourceTime:CMSampleBufferGetPresentationTimeStamp(sb)];
        self.started = YES;
    }
    if (self.input.readyForMoreMediaData && [self.input appendSampleBuffer:sb])
        self.frames++;
}
- (void)finish
{
    if (!self.stream)
        return;
    __block BOOL done = NO;
    [self.stream stopCaptureWithCompletionHandler:^(NSError *e) { done = YES; }];
    while (!done)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    if (!self.started)
        return;
    [self.input markAsFinished];
    done = NO;
    [self.writer finishWritingWithCompletionHandler:^{ done = YES; }];
    while (!done)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}
@end

// ---- the glass observer: a display stream over the panes, the same for both paths -------------

@interface Observer : NSObject <SCStreamOutput>
@property(nonatomic) SCStream *stream;
@property(nonatomic) NSArray<Pane *> *panes;
@property(nonatomic) CGRect rect;  // display points, top-left origin
@property(nonatomic) double scale;
@property(atomic) uint64_t frames;
@property(nonatomic, copy) NSString *error;
@end

@implementation Observer
- (BOOL)startOver:(CGRect)rect panes:(NSArray<Pane *> *)panes
{
    self.panes = panes;
    self.rect = rect;
    __block SCDisplay *display = nil;
    __block BOOL done = NO;
    CGDirectDisplayID main = CGMainDisplayID();
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *err) {
        for (SCDisplay *d in c.displays)
            if (d.displayID == main)
                display = d;
        if (err)
            self.error = err.localizedDescription;
        done = YES;
    }];
    while (!done)
        [NSThread sleepForTimeInterval:0.01];
    if (!display)
    {
        if (!self.error)
            self.error = @"no main display in SCShareableContent";
        return NO;
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    double sc = filter.pointPixelScale > 0 ? filter.pointPixelScale : 1;
    self.scale = sc;
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.sourceRect = rect;
    cfg.width = (size_t)(rect.size.width * sc);
    cfg.height = (size_t)(rect.size.height * sc);
    cfg.pixelFormat = 'BGRA';
    cfg.minimumFrameInterval = CMTimeMake(1, 240);
    cfg.queueDepth = 5;
    cfg.showsCursor = NO;
    self.stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
    NSError *err = nil;
    [self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("observe", DISPATCH_QUEUE_SERIAL) error:&err];
    __block BOOL ok = NO;
    done = NO;
    [self.stream startCaptureWithCompletionHandler:^(NSError *e) {
        if (e)
            self.error = e.localizedDescription;
        ok = e == nil;
        done = YES;
    }];
    while (!done)
        [NSThread sleepForTimeInterval:0.01];
    return ok;
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeScreen)
        return;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    IOSurfaceRef s = pb ? CVPixelBufferGetIOSurface(pb) : NULL;
    if (!s)
        return;
    self.frames++;
    uint64_t now = cmux_app_surface_now_ns();
    size_t h = IOSurfaceGetHeight(s);
    for (Pane *p in self.panes)
    {
        int want = p.glassExpect;
        if (want < 0)
            continue;
        CGPoint m = p.markerOnScreen;
        size_t x = (size_t)((m.x - self.rect.origin.x) * self.scale);
        size_t yTop = (size_t)((m.y - self.rect.origin.y) * self.scale);
        if (yTop >= h)
            continue;
        int on = marker_in(s, x, h - 1 - yTop);
        if (on == want)
        {
            p.glassExpect = -1;
            p.glassSeenAt = now;
            dispatch_semaphore_signal(p.glassProbe);
        }
    }
}
- (void)stop
{
    if (!self.stream)
        return;
    __block BOOL done = NO;
    [self.stream stopCaptureWithCompletionHandler:^(NSError *e) { done = YES; }];
    while (!done)
        [NSThread sleepForTimeInterval:0.01];
}
@end

// ---- the harness ----------------------------------------------------------------------------

@interface PaneView : NSView
@property(nonatomic, weak) Pane *pane;
@end
@implementation PaneView
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent *)e
{
    if (!e.isARepeat)
        [self.pane sendKey:e.keyCode down:YES];
}
- (void)keyUp:(NSEvent *)e { [self.pane sendKey:e.keyCode down:NO]; }
@end

static NSString *arg(NSArray<NSString *> *args, NSString *name, NSString *fallback)
{
    NSUInteger i = [args indexOfObject:name];
    return (i != NSNotFound && i + 1 < args.count) ? args[i + 1] : fallback;
}

static NSDictionary *percentiles(NSArray<NSNumber *> *v)
{
    if (v.count == 0)
        return @{@"n" : @0};
    NSArray<NSNumber *> *s = [v sortedArrayUsingSelector:@selector(compare:)];
    double (^at)(double) = ^double(double q) {
        NSUInteger i = (NSUInteger)llround(q * (s.count - 1));
        return s[i].doubleValue;
    };
    double sum = 0;
    for (NSNumber *n in s)
        sum += n.doubleValue;
    return @{
        @"n" : @(s.count),
        @"p50_ms" : @(at(0.5)),
        @"p95_ms" : @(at(0.95)),
        @"min_ms" : @(s.firstObject.doubleValue),
        @"max_ms" : @(s.lastObject.doubleValue),
        @"mean_ms" : @(sum / s.count)
    };
}

static double timedemo_fps(NSString *log)
{
    NSString *text = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"timed (\\d+) gametics in (\\d+) realtics"
                                                                        options:0
                                                                          error:nil];
    NSTextCheckingResult *m = text ? [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] : nil;
    if (!m)
        return 0;
    double game = [text substringWithRange:[m rangeAtIndex:1]].doubleValue;
    double real = [text substringWithRange:[m rangeAtIndex:2]].doubleValue;
    return real > 0 ? game * 35.0 / real : 0;
}

int main(int argc, const char **argv)
{
    @autoreleasepool
    {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = 1; i < argc; i++)
            [args addObject:@(argv[i])];
        NSString *doom = arg(args, @"--doom", nil), *iwad = arg(args, @"--iwad", nil);
        NSString *mode = arg(args, @"--mode", @"surface");
        double seconds = arg(args, @"--seconds", @"10").doubleValue;
        int latencyN = arg(args, @"--latency", @"0").intValue;
        BOOL timedemo = [args containsObject:@"--timedemo"];
        NSString *record = arg(args, @"--record", nil), *jsonPath = arg(args, @"--json", nil);
        NSString *logDir = arg(args, @"--logs", NSTemporaryDirectory());
        if (!doom || !iwad)
        {
            fprintf(stderr, "usage: app-surface-pane --doom DOOM --iwad WAD [--mode surface|capture|both] ...\n");
            return 2;
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        NSMutableArray<Pane *> *panes = [NSMutableArray array];
        if ([mode isEqualToString:@"surface"] || [mode isEqualToString:@"both"])
            [panes addObject:[SurfacePane new]];
        if ([mode isEqualToString:@"capture"] || [mode isEqualToString:@"both"])
            [panes addObject:[CapturePane new]];

        // Layout: the panes side by side at Doom's size plus a label strip, top-left of the screen;
        // a captured Doom window sits below it.
        CGFloat labelH = 28, gap = 8;
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        NSRect frame = NSMakeRect(screen.origin.x + 20, NSMaxY(screen) - 20 - (DOOM_H + labelH),
                                  panes.count * DOOM_W + (panes.count - 1) * gap, DOOM_H + labelH);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        window.title = @"cmux app pane: app surface vs window capture";
        NSView *root = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint, frame.size}];
        root.wantsLayer = YES;
        root.layer.backgroundColor = CGColorCreateGenericGray(0.08, 1);
        window.contentView = root;
        for (NSUInteger i = 0; i < panes.count; i++)
        {
            Pane *p = panes[i];
            PaneView *v = [[PaneView alloc] initWithFrame:NSMakeRect(i * (DOOM_W + gap), 0, DOOM_W, DOOM_H)];
            v.pane = p;
            v.wantsLayer = YES;
            v.layer.backgroundColor = CGColorCreateGenericGray(0, 1);
            v.layer.contentsGravity = kCAGravityResizeAspect;
            v.layer.magnificationFilter = kCAFilterNearest;
            [root addSubview:v];
            p.layer = v.layer;
            CATextLayer *t = [CATextLayer layer];
            t.frame = CGRectMake(i * (DOOM_W + gap) + 8, DOOM_H + 4, DOOM_W - 16, labelH - 6);
            t.fontSize = 15;
            t.foregroundColor = CGColorCreateGenericGray(1, 1);
            t.contentsScale = window.backingScaleFactor;
            t.string = p.name;
            [root.layer addSublayer:t];
            p.label = t;
            p.doomLog = [logDir stringByAppendingPathComponent:[NSString stringWithFormat:@"doom-%@.log", [p isKindOfClass:[SurfacePane class]] ? @"surface" : @"capture"]];
            if ([p isKindOfClass:[CapturePane class]])
                ((CapturePane *)p).origin = CGPointMake(screen.origin.x + 20, frame.origin.y - DOOM_H - 80);
        }
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:root.subviews.firstObject];
        [NSApp activateIgnoringOtherApps:YES];

        NSMutableDictionary *report = [@{@"mode" : mode, @"seconds" : @(seconds), @"panes" : [NSMutableArray array]} mutableCopy];
        NSMutableArray *paneReports = report[@"panes"];
        __block BOOL finished = NO;

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NSMutableArray<NSString *> *doomArgs = [@[ @"-iwad", iwad, @"-nosound", @"-nomusic" ] mutableCopy];
            if (timedemo)
                [doomArgs addObjectsFromArray:@[ @"-timedemo", @"demo1" ]];
            struct rusage self0;
            getrusage(RUSAGE_SELF, &self0);
            uint64_t t0 = cmux_app_surface_now_ns();
            for (Pane *p in panes)
            {
                if (![p startDoom:doom args:doomArgs])
                    fprintf(stderr, "app-surface-pane: could not start %s\n", doom.UTF8String);
                if ([p isKindOfClass:[CapturePane class]] && ![(CapturePane *)p attach])
                    fprintf(stderr, "app-surface-pane: capture: %s\n", ((CapturePane *)p).error.UTF8String);
            }
            [NSThread sleepForTimeInterval:2.0];  // Doom loads its WAD and starts drawing

            // Where each pane's marker is on the display (top-left-origin points), for the glass observer.
            __block CGRect windowRect = CGRectZero;
            dispatch_sync(dispatch_get_main_queue(), ^{
                CGFloat screenH = NSScreen.screens.firstObject.frame.size.height;
                NSRect wf = [window convertRectToScreen:window.contentView.frame];
                windowRect = CGRectMake(wf.origin.x, screenH - NSMaxY(wf), wf.size.width, wf.size.height);
                for (NSUInteger i = 0; i < panes.count; i++)
                {
                    Pane *p = panes[i];
                    CGSize c = p.contentSize;
                    double k = MIN(DOOM_W / c.width, DOOM_H / c.height);
                    double ox = (DOOM_W - c.width * k) / 2, oy = (DOOM_H - c.height * k) / 2;
                    NSPoint inView = NSMakePoint(ox + MARKER_AT * k, oy + MARKER_AT * k);
                    NSView *v = window.contentView.subviews[i];
                    NSPoint onScreen = [window convertPointToScreen:[v convertPoint:inView toView:nil]];
                    p.markerOnScreen = CGPointMake(onScreen.x, screenH - onScreen.y);
                }
            });
            Observer *observer = nil;
            if (latencyN > 0 && [args containsObject:@"--glass"])
            {
                observer = [Observer new];
                if (![observer startOver:windowRect panes:panes])
                {
                    fprintf(stderr, "app-surface-pane: glass observer: %s\n", observer.error.UTF8String);
                    observer = nil;
                }
            }

            Recorder *rec = nil;
            if (record)
            {
                rec = [Recorder new];
                __block BOOL ok = NO;
                dispatch_sync(dispatch_get_main_queue(), ^{ ok = [rec startWindow:window path:record]; });
                if (!ok)
                {
                    fprintf(stderr, "app-surface-pane: record: %s\n", rec.error.UTF8String);
                    rec.stream = nil;
                }
            }

            // A live frames/s label per pane, once a second.
            NSMutableArray *fpsSamples = [NSMutableArray array];
            for (NSUInteger i = 0; i < panes.count; i++)
                [fpsSamples addObject:[NSMutableArray array]];
            __block BOOL stopLabels = NO;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSMutableArray<NSNumber *> *last = [NSMutableArray array];
                for (Pane *p in panes)
                    [last addObject:@(p.frames)];
                while (!stopLabels)
                {
                    [NSThread sleepForTimeInterval:1.0];
                    for (NSUInteger i = 0; i < panes.count; i++)
                    {
                        Pane *p = panes[i];
                        uint64_t f = p.frames, d = f - last[i].unsignedLongLongValue;
                        last[i] = @(f);
                        [fpsSamples[i] addObject:@(d)];
                        NSString *s = [NSString stringWithFormat:@"%@  %llu frames/s", p.name, d];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [CATransaction begin];
                            [CATransaction setDisableActions:YES];
                            p.label.string = s;
                            [CATransaction commit];
                        });
                    }
                }
            });

            NSMutableArray *latencies = [NSMutableArray array];
            for (Pane *p in panes)
            {
                NSMutableArray *ms = [NSMutableArray array], *glass = [NSMutableArray array];
                int missed = 0, glassMissed = 0;
                // A capture that never started (no Screen Recording grant) has nothing to time.
                BOOL dead = [p isKindOfClass:[CapturePane class]] && ((CapturePane *)p).error != nil && p.frames == 0;
                for (int i = 0; i < latencyN && !dead; i++)
                {
                    int want = p.marker == 1 ? 0 : 1;
                    p.expect = want;
                    if (observer)
                        p.glassExpect = want;
                    uint64_t sent = cmux_app_surface_now_ns();
                    [p sendKey:PROBE_KEYCODE down:YES];
                    [p sendKey:PROBE_KEYCODE down:NO];
                    if (dispatch_semaphore_wait(p.probe, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0)
                        [ms addObject:@((p.seenAt - sent) / 1e6)];
                    else
                    {
                        missed++;
                        p.expect = -1;
                    }
                    if (observer)
                    {
                        if (dispatch_semaphore_wait(p.glassProbe, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0)
                            [glass addObject:@((p.glassSeenAt - sent) / 1e6)];
                        else
                        {
                            glassMissed++;
                            p.glassExpect = -1;
                        }
                    }
                    [NSThread sleepForTimeInterval:0.04 + arc4random_uniform(80) / 1000.0];
                }
                NSMutableDictionary *l = [percentiles(ms) mutableCopy];
                l[@"missed"] = @(missed);
                if (observer)
                {
                    NSMutableDictionary *g = [percentiles(glass) mutableCopy];
                    g[@"missed"] = @(glassMissed);
                    l[@"glass"] = g;
                }
                [latencies addObject:l];
            }

            struct rusage doomUsage[2] = {{{0}}};
            if (timedemo)
            {
                for (NSUInteger i = 0; i < panes.count; i++)
                {
                    int status = 0;
                    wait4(panes[i].pid, &status, 0, &doomUsage[i]);
                }
            }
            else
            {
                double left = seconds - ms_since(t0) / 1000.0;
                if (left > 0)
                    [NSThread sleepForTimeInterval:left];
            }
            stopLabels = YES;
            [observer stop];
            if (observer)
                report[@"observer_frames"] = @(observer.frames);
            double wall = ms_since(t0) / 1000.0;
            [rec finish];
            struct rusage self1;
            getrusage(RUSAGE_SELF, &self1);
            double selfCpu = (self1.ru_utime.tv_sec - self0.ru_utime.tv_sec) + (self1.ru_stime.tv_sec - self0.ru_stime.tv_sec) +
                             ((self1.ru_utime.tv_usec - self0.ru_utime.tv_usec) + (self1.ru_stime.tv_usec - self0.ru_stime.tv_usec)) / 1e6;

            for (NSUInteger i = 0; i < panes.count; i++)
            {
                Pane *p = panes[i];
                struct rusage ru = doomUsage[i];
                int status = 0;
                if (!timedemo)
                {
                    kill(p.pid, SIGKILL);
                    wait4(p.pid, &status, 0, &ru);
                }
                double doomCpu = ru.ru_utime.tv_sec + ru.ru_stime.tv_sec + (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6;
                NSArray<NSNumber *> *fps = fpsSamples[i];
                NSArray<NSNumber *> *steady = fps.count > 2 ? [fps subarrayWithRange:NSMakeRange(1, fps.count - 1)] : fps;
                double fpsSum = 0;
                for (NSNumber *n in steady)
                    fpsSum += n.doubleValue;
                NSMutableDictionary *r = [@{
                    @"path" : [p isKindOfClass:[SurfacePane class]] ? @"surface" : @"capture",
                    @"frames_shown" : @(p.frames),
                    @"pane_fps_mean" : @(steady.count ? fpsSum / steady.count : 0),
                    @"pane_fps_per_second" : fps,
                    @"latency" : latencies[i],
                    @"doom_cpu_s" : @(doomCpu),
                    @"doom_maxrss_mb" : @(ru.ru_maxrss / 1048576.0),
                    @"wall_s" : @(wall),
                } mutableCopy];
                if (timedemo)
                    r[@"timedemo_fps"] = @(timedemo_fps(p.doomLog));
                if ([p isKindOfClass:[CapturePane class]] && ((CapturePane *)p).error)
                    r[@"error"] = ((CapturePane *)p).error;
                [paneReports addObject:r];
            }
            report[@"pane_cpu_s"] = @(selfCpu);
            report[@"pane_maxrss_mb"] = @(self1.ru_maxrss / 1048576.0);
            if (rec)
                report[@"record"] = @{@"path" : record, @"frames" : @(rec.frames), @"fps" : @(rec.frames / MAX(wall - 2.0, 1)), @"error" : rec.error ?: @""};
            NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
            if (jsonPath)
                [json writeToFile:jsonPath atomically:YES];
            fwrite(json.bytes, 1, json.length, stdout);
            fputc('\n', stdout);
            finished = YES;
        });

        while (!finished)
        {
            @autoreleasepool
            {
                NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                 untilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]
                                                    inMode:NSDefaultRunLoopMode
                                                   dequeue:YES];
                if (ev)
                    [NSApp sendEvent:ev];
            }
        }
    }
    return 0;
}
