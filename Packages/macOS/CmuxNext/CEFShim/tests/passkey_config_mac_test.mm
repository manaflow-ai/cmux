// The Mac half of the passkey-configuration fix (CEFShim/src/shim_passkey_config.mm), with the
// real Objective-C class Chromium calls (scripts/cmux-next/test-passkey-config-mac.sh).
//
//   passkey_config_mac_test MODE
//
// stub-wedged-raw     the agent never answers, nothing installed: the main-thread read hangs (the
//                     watchdog ends it, exit 3). This is the launch hang of cmux#83085.
// stub-wedged-cached  the agent never answers, cache installed: every main-thread read returns
//                     (the first within the bounded wait, later ones at once), exit 0.
// stub-yes-cached     the agent says yes after 30 ms: the read is yes (the feature still works).
// stub-no-cached      the agent says no: the read is no.
// real-raw            this Mac's own agent, nothing installed: prints the answer and its time.
// real-cached         this Mac's own agent, through the cache: prints the answer and its time.
#import <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <unistd.h>

#include <chrono>
#include <cstdio>
#include <cstring>

#include "../src/passkey_config_install.h"

static Class Manager() {
  return NSClassFromString(@"ASAuthorizationWebBrowserPublicKeyCredentialManager");
}

static SEL Selector() {
  return NSSelectorFromString(@"isDeviceConfiguredForPasskeys");
}

// Stands in for the XPC call to the agent (adds the class method on a macOS before 26.2).
static void StubAgent(BOOL (^answer)(void)) {
  Class meta = object_getClass(Manager());
  const char* types = [[NSString stringWithFormat:@"%s@:", @encode(BOOL)] UTF8String];
  IMP stub = imp_implementationWithBlock(^BOOL(id) {
    return answer();
  });
  class_replaceMethod(meta, Selector(), stub, types);
}

// What Chromium does: a plain message send on the main thread.
static BOOL ReadLikeChromium() {
  using Getter = BOOL (*)(id, SEL);
  return reinterpret_cast<Getter>(objc_msgSend)(Manager(), Selector());
}

static void Watchdog(int seconds) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(seconds) * NSEC_PER_SEC),
                 dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                   printf("HUNG main thread still in isDeviceConfiguredForPasskeys after %d s\n", seconds);
                   fflush(stdout);
                   _exit(3);
                 });
}

static long TimedRead(BOOL* out) {
  auto start = std::chrono::steady_clock::now();
  *out = ReadLikeChromium();
  return static_cast<long>(
      std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count());
}

int main(int argc, char** argv) {
  @autoreleasepool {
    if (argc != 2) {
      fprintf(stderr, "usage: %s MODE\n", argv[0]);
      return 2;
    }
    const char* mode = argv[1];
    if (!Manager()) {
      printf("SKIP no ASAuthorizationWebBrowserPublicKeyCredentialManager\n");
      return 0;
    }
    bool stub = strncmp(mode, "stub-", 5) == 0;
    bool cached = strstr(mode, "-cached") != nullptr;
    if (stub) {
      if (strcmp(mode, "stub-wedged-raw") == 0 || strcmp(mode, "stub-wedged-cached") == 0) {
        StubAgent(^BOOL {
          for (;;) pause();
        });
      } else if (strcmp(mode, "stub-yes-cached") == 0) {
        StubAgent(^BOOL {
          usleep(30000);
          return YES;
        });
      } else if (strcmp(mode, "stub-no-cached") == 0) {
        StubAgent(^BOOL {
          return NO;
        });
      } else {
        fprintf(stderr, "unknown mode %s\n", mode);
        return 2;
      }
    } else if (!class_getClassMethod(Manager(), Selector())) {
      printf("SKIP this macOS has no isDeviceConfiguredForPasskeys (before 26.2)\n");
      return 0;
    }
    Watchdog(stub ? 5 : 30);
    if (cached && cmux_shim::InstallPasskeyConfigurationCache() != 1) {
      printf("FAIL the cache did not install\n");
      return 1;
    }
    BOOL first = NO;
    long first_ms = TimedRead(&first);
    BOOL later = NO;
    long later_ms = 0;
    for (int i = 0; i < 20; ++i) later_ms += TimedRead(&later);
    printf("%s first=%s %ld ms, 20 more reads %ld ms total, cached=%d\n", mode, first ? "yes" : "no", first_ms,
           later_ms, cmux_shim::PasskeyConfigurationCached());
    if (strcmp(mode, "stub-wedged-cached") == 0) {
      if (first_ms > 1000 || later_ms > 100) {
        printf("FAIL a wedged agent stalled the main thread\n");
        return 1;
      }
    } else if (strcmp(mode, "stub-yes-cached") == 0) {
      if (!first || !later) {
        printf("FAIL a configured Mac must read yes\n");
        return 1;
      }
    } else if (strcmp(mode, "stub-no-cached") == 0) {
      if (first || later) {
        printf("FAIL an unconfigured Mac must read no\n");
        return 1;
      }
    }
    printf("OK %s\n", mode);
    return 0;
  }
}
