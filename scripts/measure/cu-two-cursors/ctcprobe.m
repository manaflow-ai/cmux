// The target of cu-two-cursors (guest.sh, ctc.py): one window per agent, side by side, each logging
// the clicks and keys it receives and drawing a dot where each click landed, so the video shows
// what each agent's cursor did.
//   ctcprobe target TITLE X Y W H LOG
//                                 a regular app with one window TITLE, its content W x H points with
//                                 its top-left at X,Y (global points, top-left origin), a text field
//                                 "Notes" and a button "Done";
//                                 one line per event to LOG: "<unix s> <TITLE> <kind> <x> <y>"
//                                 (window points, top-left origin), "<unix s> <TITLE> button",
//                                 "<unix s> <TITLE> text <value>" when the field changes
//   ctcprobe windows              prints the on-screen windows front to back as JSON lines
//                                 {"id","pid","owner","layer","alpha","x","y","w","h"}, so a run
//                                 can say whether the agent cursors' panels were up and where
// The screen, park and allow-capture helpers come from cu-pointer-stays/cpsprobe.m.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>

static FILE *logf_;
static NSString *title_;
static void logline(NSString *s) {
  fprintf(logf_, "%.3f %s %s\n", [[NSDate date] timeIntervalSince1970], title_.UTF8String, s.UTF8String);
  fflush(logf_);
}

@interface CTCView : NSView
@property(strong) NSMutableArray<NSValue *> *dots;
@end
@implementation CTCView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)drawRect:(NSRect)r {
  [[NSColor colorWithCalibratedWhite:0.97 alpha:1] setFill];
  NSRectFill(r);
  // A light grid, so a glide between two points reads as motion.
  [[NSColor colorWithCalibratedWhite:0.88 alpha:1] setStroke];
  for (CGFloat x = 0; x < self.bounds.size.width; x += 80) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x, 0)];
    [p lineToPoint:NSMakePoint(x, self.bounds.size.height)];
    [p stroke];
  }
  for (CGFloat y = 0; y < self.bounds.size.height; y += 80) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(0, y)];
    [p lineToPoint:NSMakePoint(self.bounds.size.width, y)];
    [p stroke];
  }
  [[NSColor colorWithCalibratedWhite:0.35 alpha:0.85] setFill];
  NSUInteger i = 0;
  for (NSValue *v in self.dots) {
    NSPoint p = v.pointValue;
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x - 7, p.y - 7, 14, 14)] fill];
    NSString *n = [NSString stringWithFormat:@"%lu", (unsigned long)++i];
    [n drawAtPoint:NSMakePoint(p.x + 9, p.y - 8)
        withAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:12], NSForegroundColorAttributeName : NSColor.darkGrayColor}];
  }
}
@end

@interface CTCTarget : NSObject <NSApplicationDelegate, NSTextFieldDelegate>
@property(strong) NSWindow *window;
@property(strong) CTCView *view;
@property NSRect place;
@end
@implementation CTCTarget
- (void)pressed:(id)sender { logline(@"button"); }
- (void)controlTextDidChange:(NSNotification *)n {
  logline([NSString stringWithFormat:@"text %@", [(NSTextField *)n.object stringValue]]);
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
  NSRect screen = NSScreen.mainScreen.frame;
  CGFloat w = self.place.size.width, h = self.place.size.height;
  // AppKit's origin is the bottom-left of the main screen; the caller's is its top-left.
  NSRect content = NSMakeRect(self.place.origin.x, screen.size.height - self.place.origin.y - h, w, h);
  self.window = [[NSWindow alloc] initWithContentRect:content
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
  self.window.title = title_;
  self.window.releasedWhenClosed = NO;
  self.view = [[CTCView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
  self.view.dots = [NSMutableArray array];
  NSTextField *field = [NSTextField textFieldWithString:@""];
  field.placeholderString = @"Notes";
  field.frame = NSMakeRect(20, 20, w - 220, 28);
  field.delegate = self;
  field.accessibilityLabel = @"Notes";
  [self.view addSubview:field];
  NSButton *button = [NSButton buttonWithTitle:@"Done" target:self action:@selector(pressed:)];
  button.frame = NSMakeRect(w - 180, 18, 160, 32);
  [self.view addSubview:button];
  self.window.contentView = self.view;
  [self.window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
  NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskKeyDown;
  [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                        handler:^NSEvent *(NSEvent *e) {
                                          if (e.type == NSEventTypeKeyDown) {
                                            logline(@"key");
                                            return e;
                                          }
                                          NSPoint p = [self.view convertPoint:e.locationInWindow fromView:nil];
                                          BOOL down = e.type == NSEventTypeLeftMouseDown;
                                          logline([NSString stringWithFormat:@"%@ %.1f %.1f", down ? @"down" : @"up", p.x, p.y]);
                                          if (down && e.window == self.window) {
                                            [self.view.dots addObject:[NSValue valueWithPoint:p]];
                                            self.view.needsDisplay = YES;
                                          }
                                          return e;
                                        }];
  logline(@"ready");
}
@end

int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc == 2 && strcmp(argv[1], "windows") == 0) {
      CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
      for (NSDictionary *w in (__bridge NSArray *)list) {
        CGRect b;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b);
        NSDictionary *row = @{
          @"id" : w[(id)kCGWindowNumber] ?: @0,
          @"pid" : w[(id)kCGWindowOwnerPID] ?: @0,
          @"owner" : w[(id)kCGWindowOwnerName] ?: @"",
          @"name" : w[(id)kCGWindowName] ?: @"",
          @"layer" : w[(id)kCGWindowLayer] ?: @0,
          @"alpha" : w[(id)kCGWindowAlpha] ?: @0,
          @"x" : @(b.origin.x), @"y" : @(b.origin.y), @"w" : @(b.size.width), @"h" : @(b.size.height)
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
        printf("%s\n", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String);
      }
      if (list) CFRelease(list);
      return 0;
    }
    if (argc != 8 || strcmp(argv[1], "target") != 0) {
      fprintf(stderr, "usage: ctcprobe target TITLE X Y W H LOG | windows\n");
      return 2;
    }
    title_ = @(argv[2]);
    logf_ = fopen(argv[7], "a");
    if (!logf_) return 1;
    NSApplication *app = [NSApplication sharedApplication];
    app.activationPolicy = NSApplicationActivationPolicyRegular;
    CTCTarget *delegate = [CTCTarget new];
    delegate.place = NSMakeRect(atof(argv[3]), atof(argv[4]), atof(argv[5]), atof(argv[6]));
    app.delegate = delegate;
    [app run];
    return 0;
  }
}
