// Chromium's reads of +[ASAuthorizationWebBrowserPublicKeyCredentialManager
// isDeviceConfiguredForPasskeys] come from passkey_config_cache.h, never from a synchronous XPC call
// on the main thread (cmux#83085: a wedged AuthenticationServicesAgent hung every launch in
// cef_initialize). The feature (WebAuthnICloudKeychainUseDeviceConfiguredForPasskeys) stays on:
// Chromium still asks, and gets Apple's own answer, probed on a background queue.
//
// No CEF here, so scripts/cmux-next/test-passkey-config-mac.sh links it alone against a stub agent.

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <atomic>

#include "passkey_config_cache.h"
#include "passkey_config_install.h"

namespace cmux_shim {

namespace {

// The first read waits this long for the probe started at load; after it, no read waits.
constexpr std::chrono::milliseconds kFirstWait(250);
// An answer older than this is refreshed in the background (the person may turn iCloud Keychain on).
constexpr std::chrono::milliseconds kMaxAge(60000);

PasskeyConfigCache* g_cache = nullptr;
std::atomic<int> g_state{0};  // 0 not tried, 1 installed, -1 nothing to install

// Chromium's check before macOS 26.2 (and with the feature off): an iCloud account on this Mac.
bool ICloudAccountFallback() {
  @autoreleasepool {
    return [[NSFileManager defaultManager] ubiquityIdentityToken] != nil;
  }
}

}  // namespace

int InstallPasskeyConfigurationCache() {
  int expected = 0;
  if (!g_state.compare_exchange_strong(expected, 2)) return expected == 1 ? 1 : 0;
  Class manager = NSClassFromString(@"ASAuthorizationWebBrowserPublicKeyCredentialManager");
  SEL selector = NSSelectorFromString(@"isDeviceConfiguredForPasskeys");
  Method method = manager ? class_getClassMethod(manager, selector) : nullptr;
  if (!method) {  // before macOS 26.2: Chromium never makes the call
    g_state = -1;
    return 0;
  }
  using Getter = BOOL (*)(id, SEL);
  Getter original = reinterpret_cast<Getter>(method_getImplementation(method));
  dispatch_queue_t queue = dispatch_queue_create("com.cmux.passkey-config-probe", DISPATCH_QUEUE_SERIAL);
  dispatch_set_target_queue(queue, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
  g_cache = new PasskeyConfigCache(
      [manager, selector, original] {
        @autoreleasepool {
          return original(manager, selector) == YES;
        }
      },
      ICloudAccountFallback,
      [queue](std::function<void()> work) {
        auto* boxed = new std::function<void()>(std::move(work));
        dispatch_async_f(queue, boxed, [](void* context) {
          auto* fn = static_cast<std::function<void()>*>(context);
          (*fn)();
          delete fn;
        });
      },
      kFirstWait, kMaxAge);
  g_cache->Start();
  IMP cached = imp_implementationWithBlock(^BOOL(id) {
    return g_cache->Answer() ? YES : NO;
  });
  method_setImplementation(method, cached);
  g_state = 1;
  return 1;
}

int PasskeyConfigurationCached() {
  return g_cache ? g_cache->Cached() : -2;
}

}  // namespace cmux_shim
