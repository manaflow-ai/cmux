// Chromium subprocess (renderer, GPU, utility, plugin, alerts) of the remote
// browser host, Contents/Helpers/cmux-remote-browser-host.app. The same binary
// is copied into its five "cmux-remote-browser-host Helper (Kind).app" bundles
// by scripts/cmux-next/embed-remote-browser-host.sh (rbh_write_bundle), the way
// helper_main.mm serves the app's own helpers.
//
// It does exactly what the host binary does when CEF starts it with --type=
// (rb_shim_run in cmux-tui/crates/cmux-remote-browser-host/csrc/rb_shim.mm):
// enter Chromium's sandbox, load CEF as a helper and run cef_execute_process
// with no CefApp. The host registers no custom schemes, so there is no scheme
// registration here. The sandbox comes first, before the framework loads, as
// in helper_main.mm. Calling the C API directly (with the same cef_api_hash
// version handshake as CefExecuteProcess) avoids pulling CefAppCppToC and the
// C++ wrapper graph into all five helper bundles. Before this, each helper was
// a copy of the 3.6 MB host binary (cmux#42190).

#include <cstring>

#include "include/capi/cef_app_capi.h"
#include "include/cef_api_hash.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }
  // Configure the framework's CEF API version and verify header/library parity
  // the same way CefExecuteProcess() does, without pulling in CefAppCppToC.
  const char* api_hash = cef_api_hash(CEF_API_VERSION, 0);
  if (!api_hash || std::strcmp(api_hash, CEF_API_HASH_PLATFORM) != 0) {
    return 1;
  }
  cef_main_args_t main_args = {};
  main_args.argc = argc;
  main_args.argv = argv;
  return cef_execute_process(&main_args, nullptr, nullptr);
}
