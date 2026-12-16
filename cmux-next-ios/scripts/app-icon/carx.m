// carx: write the flattened renditions whose names start with PREFIX from a compiled
// Assets.car as PNG files, one per rendition name. These are the opaque, full-bleed images
// actool flattens from AppIcon.icon: the ones App Store Connect and SpringBoard show.
// Reads the catalog through CoreUI (private framework, read-only); a dev tool, never shipped.
//
// Usage: carx Assets.car PREFIX OUTDIR      (built and run by export-app-icon.sh)
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>

static id send(id obj, NSString *sel) {
  return ((id(*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString(sel));
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc != 4) { fprintf(stderr, "usage: carx Assets.car PREFIX OUTDIR\n"); return 2; }
    NSString *prefix = @(argv[2]), *outdir = @(argv[3]);
    if (![[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreUI.framework"] load]) {
      fprintf(stderr, "carx: cannot load CoreUI\n"); return 1;
    }
    NSError *err = nil;
    id catalog = ((id(*)(id, SEL, id, NSError **))objc_msgSend)(
        [NSClassFromString(@"CUICatalog") alloc], NSSelectorFromString(@"initWithURL:error:"),
        [NSURL fileURLWithPath:@(argv[1])], &err);
    if (!catalog) { fprintf(stderr, "carx: %s\n", err.description.UTF8String); return 1; }
    id store = send(catalog, @"_themeStore");
    NSArray *keys = send(send(store, @"themeStore"), @"allAssetKeys");
    NSMutableSet *written = [NSMutableSet set];
    for (id key in keys) {
      const void *keyList = ((const void *(*)(id, SEL))objc_msgSend)(key, NSSelectorFromString(@"keyList"));
      id rendition = ((id(*)(id, SEL, const void *))objc_msgSend)(store, NSSelectorFromString(@"renditionWithKey:"), keyList);
      if (!rendition || ![rendition respondsToSelector:NSSelectorFromString(@"unslicedImage")]) continue;
      NSString *name = send(rendition, @"name");
      if (![name hasPrefix:prefix] || [written containsObject:name]) continue;
      CGImageRef image = ((CGImageRef(*)(id, SEL))objc_msgSend)(rendition, NSSelectorFromString(@"unslicedImage"));
      if (!image) continue;
      NSURL *url = [NSURL fileURLWithPath:[outdir stringByAppendingPathComponent:name]];
      CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
      if (!dest) { fprintf(stderr, "carx: cannot write %s\n", url.path.UTF8String); return 1; }
      CGImageDestinationAddImage(dest, image, NULL);
      bool ok = CGImageDestinationFinalize(dest);
      CFRelease(dest);
      if (!ok) { fprintf(stderr, "carx: cannot write %s\n", url.path.UTF8String); return 1; }
      [written addObject:name];
      printf("%s %zux%zu\n", name.UTF8String, CGImageGetWidth(image), CGImageGetHeight(image));
    }
    if (written.count == 0) { fprintf(stderr, "carx: no rendition starts with %s\n", argv[2]); return 1; }
  }
  return 0;
}
