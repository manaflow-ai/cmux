// shim_passkey_config.mm: Chromium's passkey-configuration reads come from a cache filled off the
// main thread (passkey_config_cache.h). No CEF types, so the Mac test links it alone.
#pragma once

namespace cmux_shim {

// Starts the background probe and answers Chromium's reads from the cache from here on. Call after
// the CEF framework (which links AuthenticationServices) is loaded and before CefInitialize. 1 when
// installed, 0 when this macOS has no such call (before 26.2) or it was tried before and failed.
int InstallPasskeyConfigurationCache();

// 1 yes, 0 no, -1 no answer yet, -2 not installed.
int PasskeyConfigurationCached();

}  // namespace cmux_shim
