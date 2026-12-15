// A virtual display at a given refresh rate (CoreGraphics' private CGVirtualDisplay, as display
// tools use it). It lives as long as the returned object.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "vdisplay.h"

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue;
@property(retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) CGDirectDisplayID displayID;
@end

static id keep;

uint32_t lh_virtual_display(unsigned w, unsigned h, double hz)
{
    Class D = NSClassFromString(@"CGVirtualDisplayDescriptor"), V = NSClassFromString(@"CGVirtualDisplay"),
          M = NSClassFromString(@"CGVirtualDisplayMode"), S = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!D || !V || !M || !S) return 0;
    CGVirtualDisplayDescriptor *d = [D new];
    d.queue = dispatch_get_main_queue();
    d.name = @"lhbench 120 Hz";
    d.maxPixelsWide = w; d.maxPixelsHigh = h;
    d.sizeInMillimeters = CGSizeMake(w * 0.25, h * 0.25);
    d.vendorID = 0x3456; d.productID = 0x1234; d.serialNum = 0x0001;
    CGVirtualDisplay *v = [[V alloc] initWithDescriptor:d];
    if (!v) return 0;
    CGVirtualDisplaySettings *s = [S new];
    s.hiDPI = 0;
    s.modes = @[[[M alloc] initWithWidth:w height:h refreshRate:hz]];
    if (![v applySettings:s]) return 0;
    keep = v;
    return v.displayID;
}
