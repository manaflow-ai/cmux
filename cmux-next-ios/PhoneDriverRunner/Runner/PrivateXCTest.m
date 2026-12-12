#import "PrivateXCTest.h"
#import <XCTest/XCTest.h>
#import <objc/message.h>
#import <objc/runtime.h>

@implementation PDTouchStep
+ (instancetype)step:(CGPoint)p at:(double)t phase:(NSInteger)phase {
    PDTouchStep *s = [PDTouchStep new];
    s.point = p; s.offset = t; s.phase = phase;
    return s;
}
+ (instancetype)down:(CGPoint)p at:(double)t { return [self step:p at:t phase:0]; }
+ (instancetype)move:(CGPoint)p at:(double)t { return [self step:p at:t phase:1]; }
+ (instancetype)up:(CGPoint)p at:(double)t { return [self step:p at:t phase:2]; }
@end

static NSError *PDError(NSString *what) {
    return [NSError errorWithDomain:@"dev.cmux.phonedriver" code:1 userInfo:@{NSLocalizedDescriptionKey: what}];
}

static id PDSynthesizer(void) {
    XCUIDevice *device = XCUIDevice.sharedDevice;
    SEL sel = NSSelectorFromString(@"eventSynthesizer");
    if (![device respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(device, sel);
}

/// Sends a record through the synthesizer and waits (spinning the current run loop if on main) for its reply.
static BOOL PDSend(id record, NSError **error) {
    id synth = PDSynthesizer();
    SEL sel = NSSelectorFromString(@"synthesizeEvent:completion:");
    if (!synth || ![synth respondsToSelector:sel]) {
        if (error) *error = PDError(@"event synthesis is not available in this XCTest");
        return NO;
    }
    __block BOOL done = NO, ok = NO;
    __block NSError *failure = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^completion)(BOOL, NSError *) = ^(BOOL result, NSError *err) {
        ok = result; failure = err; done = YES;
        dispatch_semaphore_signal(sem);
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(synth, sel, record, completion);
    if (NSThread.isMainThread) {
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:60];
        while (!done && [limit timeIntervalSinceNow] > 0) {
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
        }
    } else {
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
    }
    if (!done) { if (error) *error = PDError(@"the phone did not confirm the event in 60 s"); return NO; }
    if (!ok && error) *error = failure ?: PDError(@"the phone refused the event");
    return ok;
}

static long long PDDisplayID = -1;

static id PDRecord(NSString *name, NSInteger orientation) {
    Class cls = NSClassFromString(@"XCSynthesizedEventRecord");
    id rec = [cls alloc];
    SEL withDisplay = NSSelectorFromString(@"initWithName:displayID:interfaceOrientation:");
    if (PDDisplayID >= 0 && [rec respondsToSelector:withDisplay]) {
        return ((id (*)(id, SEL, id, long long, NSInteger))objc_msgSend)(rec, withDisplay, name, PDDisplayID, orientation);
    }
    SEL withOrientation = NSSelectorFromString(@"initWithName:interfaceOrientation:");
    if ([rec respondsToSelector:withOrientation]) {
        return ((id (*)(id, SEL, id, NSInteger))objc_msgSend)(rec, withOrientation, name, orientation);
    }
    return ((id (*)(id, SEL, id))objc_msgSend)(rec, NSSelectorFromString(@"initWithName:"), name);
}

@implementation PDPrivate

+ (void)setDisplayID:(long long)displayID { PDDisplayID = displayID; }

+ (BOOL)canSynthesize {
    return NSClassFromString(@"XCSynthesizedEventRecord") && NSClassFromString(@"XCPointerEventPath") && PDSynthesizer();
}

+ (BOOL)synthesizeTouchPaths:(NSArray<NSArray<PDTouchStep *> *> *)paths orientation:(NSInteger)orientation error:(NSError **)error {
    if (![self canSynthesize]) { if (error) *error = PDError(@"event synthesis is not available"); return NO; }
    id record = PDRecord(@"cmux touch", orientation);
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    for (NSArray<PDTouchStep *> *steps in paths) {
        if (steps.count == 0 || steps[0].phase != 0) continue;
        id path = ((id (*)(id, SEL, CGPoint, double))objc_msgSend)([pathClass alloc], NSSelectorFromString(@"initForTouchAtPoint:offset:"), steps[0].point, steps[0].offset);
        for (NSUInteger i = 1; i < steps.count; i++) {
            PDTouchStep *s = steps[i];
            if (s.phase == 1) {
                ((void (*)(id, SEL, CGPoint, double))objc_msgSend)(path, NSSelectorFromString(@"moveToPoint:atOffset:"), s.point, s.offset);
            } else if (s.phase == 2) {
                ((void (*)(id, SEL, double))objc_msgSend)(path, NSSelectorFromString(@"liftUpAtOffset:"), s.offset);
            } else {
                // A second press on the same path (double tap) starts its own path in the same record.
                ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
                path = ((id (*)(id, SEL, CGPoint, double))objc_msgSend)([pathClass alloc], NSSelectorFromString(@"initForTouchAtPoint:offset:"), s.point, s.offset);
            }
        }
        ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
    }
    return PDSend(record, error);
}

+ (BOOL)typeText:(NSString *)text charactersPerSecond:(NSUInteger)speed error:(NSError **)error {
    if (![self canSynthesize]) { if (error) *error = PDError(@"event synthesis is not available"); return NO; }
    id record = PDRecord(@"cmux type", 1);
    id path = ((id (*)(id, SEL))objc_msgSend)([NSClassFromString(@"XCPointerEventPath") alloc], NSSelectorFromString(@"initForTextInput"));
    ((void (*)(id, SEL, id, double, NSUInteger, BOOL))objc_msgSend)(path, NSSelectorFromString(@"typeText:atOffset:typingSpeed:shouldRedact:"), text, 0.0, speed, NO);
    ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
    return PDSend(record, error);
}

+ (BOOL)typeKey:(NSString *)key modifiers:(NSUInteger)modifiers count:(NSUInteger)count error:(NSError **)error {
    if (![self canSynthesize]) { if (error) *error = PDError(@"event synthesis is not available"); return NO; }
    id record = PDRecord(@"cmux key", 1);
    id path = ((id (*)(id, SEL))objc_msgSend)([NSClassFromString(@"XCPointerEventPath") alloc], NSSelectorFromString(@"initForTextInput"));
    for (NSUInteger i = 0; i < MAX(count, (NSUInteger)1); i++) {
        ((void (*)(id, SEL, id, NSUInteger, double))objc_msgSend)(path, NSSelectorFromString(@"typeKey:modifiers:atOffset:"), key, modifiers, 0.05 * i);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
    return PDSend(record, error);
}

+ (BOOL)pressLock {
    XCUIDevice *device = XCUIDevice.sharedDevice;
    SEL sel = NSSelectorFromString(@"pressLockButton");
    if (![device respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(device, sel);
    return YES;
}

+ (NSArray<NSNumber *> *)activeApplicationPIDs {
    XCUIDevice *device = XCUIDevice.sharedDevice;
    SEL axSel = NSSelectorFromString(@"accessibilityInterface");
    if (![device respondsToSelector:axSel]) return @[];
    id ax = ((id (*)(id, SEL))objc_msgSend)(device, axSel);
    SEL activeSel = NSSelectorFromString(@"activeApplications");
    if (![ax respondsToSelector:activeSel]) return @[];
    NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ax, activeSel);
    NSMutableArray<NSNumber *> *pids = [NSMutableArray array];
    for (id app in apps) {
        if ([app respondsToSelector:NSSelectorFromString(@"processIdentifier")]) {
            pid_t pid = ((pid_t (*)(id, SEL))objc_msgSend)(app, NSSelectorFromString(@"processIdentifier"));
            if (pid > 0) [pids addObject:@(pid)];
        }
    }
    return pids;
}

+ (nullable NSString *)bundleIDForPID:(pid_t)pid {
    static NSMutableDictionary<NSNumber *, NSString *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    @synchronized (cache) {
        if (cache[@(pid)]) return cache[@(pid)];
    }
    NSString *found = nil;
    // testmanagerd knows every process: ask it through the runner's daemon session.
    Class sessionClass = NSClassFromString(@"XCTRunnerDaemonSession");
    id session = [sessionClass respondsToSelector:NSSelectorFromString(@"sharedSession")] ? ((id (*)(id, SEL))objc_msgSend)(sessionClass, NSSelectorFromString(@"sharedSession")) : nil;
    id proxy = [session respondsToSelector:NSSelectorFromString(@"daemonProxy")] ? ((id (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"daemonProxy")) : nil;
    SEL ask = NSSelectorFromString(@"_XCT_requestBundleIDForPID:reply:");
    if (proxy && [proxy respondsToSelector:ask]) {
        __block NSString *bundle = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        void (^reply)(NSString *, NSError *) = ^(NSString *b, NSError *e) { bundle = b; dispatch_semaphore_signal(sem); };
        ((void (*)(id, SEL, pid_t, id))objc_msgSend)(proxy, ask, pid, reply);
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        found = bundle;
    }
    if (found.length == 0) {
        XCUIDevice *device = XCUIDevice.sharedDevice;
        id monitor = [device respondsToSelector:NSSelectorFromString(@"applicationMonitor")] ? ((id (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"applicationMonitor")) : nil;
        SEL procSel = NSSelectorFromString(@"applicationProcessWithPID:");
        id process = [monitor respondsToSelector:procSel] ? ((id (*)(id, SEL, pid_t))objc_msgSend)(monitor, procSel, pid) : nil;
        if ([process respondsToSelector:NSSelectorFromString(@"bundleID")]) found = ((id (*)(id, SEL))objc_msgSend)(process, NSSelectorFromString(@"bundleID"));
    }
    if (found.length > 0) {
        @synchronized (cache) { cache[@(pid)] = found; }
    }
    return found.length > 0 ? found : nil;
}

+ (void)disableQuiescence:(id)application {
    SEL sel = NSSelectorFromString(@"setIdleAnimationWaitEnabled:");
    if ([application respondsToSelector:sel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(application, sel, NO);
    }
}


static void PDNoWait0(id self, SEL _cmd) {}
static void PDNoWait1(id self, SEL _cmd, BOOL a) {}
static void PDNoWait2(id self, SEL _cmd, BOOL a, BOOL b) {}
static void PDNoWait3(id self, SEL _cmd, BOOL a, BOOL b, BOOL c) {}

+ (NSInteger)disableQuiescenceEverywhere {
    struct { const char *cls; const char *sel; IMP imp; } waits[] = {
        {"XCUIApplication", "_waitForQuiescence", (IMP)PDNoWait0},
        {"XCUIApplication", "_waitForQuiescenceAsPreEvent:", (IMP)PDNoWait1},
        {"XCUIApplicationProcess", "waitForQuiescenceIncludingAnimationsIdle:isPreEvent:", (IMP)PDNoWait2},
        {"XCUIApplicationProcess", "waitForQuiescenceIncludingAnimationsIdle:usingActivity:isPreEvent:", (IMP)PDNoWait3},
        {"XCAXClient_iOS", "waitForQuiescenceOnAllForegroundApplicationsAsPreEvent:", (IMP)PDNoWait1},
    };
    NSInteger n = 0;
    for (size_t i = 0; i < sizeof(waits) / sizeof(waits[0]); i++) {
        Class cls = objc_getClass(waits[i].cls);
        Method method = cls ? class_getInstanceMethod(cls, sel_registerName(waits[i].sel)) : NULL;
        if (method) { method_setImplementation(method, waits[i].imp); n++; }
    }
    return n;
}

+ (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    XCUIDevice *device = XCUIDevice.sharedDevice;
    id ax = [device respondsToSelector:NSSelectorFromString(@"accessibilityInterface")] ? ((id (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"accessibilityInterface")) : nil;
    d[@"axClass"] = ax ? NSStringFromClass([ax class]) : @"nil";
    if ([ax respondsToSelector:NSSelectorFromString(@"activeApplications")]) {
        NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ax, NSSelectorFromString(@"activeApplications"));
        d[@"active"] = [apps valueForKey:@"description"] ?: @[];
    }
    id monitor = [device respondsToSelector:NSSelectorFromString(@"applicationMonitor")] ? ((id (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"applicationMonitor")) : nil;
    d[@"monitorClass"] = monitor ? NSStringFromClass([monitor class]) : @"nil";
    NSMutableArray *screens = [NSMutableArray array];
    for (XCUIScreen *screen in XCUIScreen.screens) {
        [screens addObject:@{
            @"displayID": [screen valueForKey:@"displayID"] ?: @(-1),
            @"bounds": NSStringFromCGRect([[screen valueForKey:@"bounds"] CGRectValue]),
            @"scale": [screen valueForKey:@"scale"] ?: @0,
            @"main": @(screen == XCUIScreen.mainScreen),
        }];
    }
    d[@"screens"] = screens;
    return d;
}

@end
