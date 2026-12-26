// webkit-pools-reconfig: how much main-thread work one display reconfiguration costs an app with N WKProcessPools.
// Usage: WebKitPoolsReconfig POOLS ROUNDS
// hang-watch c357038328 (cmuxterm-hq#46286): a CoreGraphics display reconfiguration reaches WebKit's one
// CGDisplayRegisterReconfigurationCallback, which calls screenPropertiesChanged on every WebProcessPool; each pool
// then collects screen properties (WindowServer round trips, SLSDisplayGetPreferHDR10) on the main thread. On a
// starved host one collection blocked cmux's main thread 7-11 s. This probe makes POOLS pools (one loaded WKWebView
// each, the shape of cmux's PageProcessPool.shared / AgentPaneView.processPool / the default pool), then ROUNDS
// times adds and removes a private CGVirtualDisplay and sums the main run loop's busy time (AfterWaiting ->
// BeforeWaiting) in the 1.5 s after each change. Prints per change "change N add|remove busy_ms=X longest_ms=Y" and
// "POOLS-RECONFIG pools=P changes=C busy_ms_p50=X longest_ms_p50=Y".
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <mach/mach_time.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide, maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID, vendorID, serialNum;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) CGDirectDisplayID displayID;
@end

static double nowMs(void) {
  static mach_timebase_info_data_t base;
  if (!base.denom) mach_timebase_info(&base);
  return (double)mach_absolute_time() * base.numer / base.denom / 1e6;
}

static double wokeAt = 0, busy = 0, longest = 0;
static BOOL counting = NO;

static void observe(CFRunLoopObserverRef observer, CFRunLoopActivity activity, void *info) {
  if (activity == kCFRunLoopAfterWaiting) wokeAt = nowMs();
  else if (activity == kCFRunLoopBeforeWaiting && wokeAt > 0) {
    double spent = nowMs() - wokeAt;
    wokeAt = 0;
    if (counting) { busy += spent; longest = MAX(longest, spent); }
  }
}

static int compare(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void spin(double seconds) {
  [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static CGVirtualDisplay *addDisplay(dispatch_queue_t queue) {
  CGVirtualDisplayDescriptor *descriptor = [CGVirtualDisplayDescriptor new];
  descriptor.queue = queue;
  descriptor.name = @"pools-reconfig";
  descriptor.maxPixelsWide = 1280;
  descriptor.maxPixelsHigh = 800;
  descriptor.sizeInMillimeters = CGSizeMake(300, 190);
  descriptor.productID = 0x5052; descriptor.vendorID = 0x3fe; descriptor.serialNum = 0x5052;
  CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
  CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
  settings.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:1280 height:800 refreshRate:60]];
  settings.hiDPI = 0;
  if (![display applySettings:settings]) { fprintf(stderr, "applySettings failed\n"); return nil; }
  return display;
}

int main(int argc, const char **argv) {
  @autoreleasepool {
    int pools = argc > 1 ? atoi(argv[1]) : 1, rounds = argc > 2 ? atoi(argv[2]) : 5;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    CFRunLoopObserverRef observer = CFRunLoopObserverCreate(NULL, kCFRunLoopAfterWaiting | kCFRunLoopBeforeWaiting, true, 0, observe, NULL);
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);

    NSMutableArray *keep = [NSMutableArray array];
    for (int i = 0; i < pools; i++) {
      WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
      // Pool 0 is the default pool (a browser tab's); each further one is its own WKProcessPool, as cmux's are.
      if (i > 0) configuration.processPool = [WKProcessPool new];
      configuration.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
      NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(40 + 30 * i, 40, 320, 200)
                                                     styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
      window.releasedWhenClosed = NO;
      WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 320, 200) configuration:configuration];
      window.contentView = view;
      [window orderFrontRegardless];
      [view loadHTMLString:[NSString stringWithFormat:@"<!doctype html><body style='background:#%06x'>pool %d</body>", 0x203040 + i * 0x101010, i] baseURL:nil];
      [keep addObject:@[window, view]];
    }
    spin(4.0);  // web processes up, first screen properties sent

    dispatch_queue_t queue = dispatch_queue_create("pools-reconfig", DISPATCH_QUEUE_SERIAL);
    int changes = rounds * 2;
    double busyAll[400], longestAll[400];
    int n = 0;
    for (int r = 0; r < rounds && n + 1 < 400; r++) {
      for (int step = 0; step < 2; step++) {
        busy = 0; longest = 0; counting = YES;
        static CGVirtualDisplay *display;
        if (step == 0) display = addDisplay(queue); else display = nil;
        spin(1.5);
        counting = NO;
        busyAll[n] = busy; longestAll[n] = longest; n++;
        printf("change %d %s busy_ms=%.1f longest_ms=%.1f\n", n, step == 0 ? "add" : "remove", busy, longest);
        fflush(stdout);
        spin(0.5);
      }
    }
    qsort(busyAll, n, sizeof(double), compare);
    qsort(longestAll, n, sizeof(double), compare);
    printf("POOLS-RECONFIG pools=%d changes=%d busy_ms_p50=%.1f busy_ms_max=%.1f longest_ms_p50=%.1f longest_ms_max=%.1f\n",
           pools, changes, busyAll[n / 2], busyAll[n - 1], longestAll[n / 2], longestAll[n - 1]);
  }
  return 0;
}
