// Pages' location in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md §7.2).
// Chromium runs in cmux's process, so its own CoreLocation source asks macOS for cmux's Location Services
// grant. With a fork that has the external location API (include/cef_cmux.h, API 42) and a host whose
// build has the helper (cmux_shim_capture_use_helper_location), the fork's location source is this file:
// Chromium's permission state and CoreLocationProvider run unchanged on the helper's worker, which runs
// CoreLocation under the helper's own grant (cmux-tui/crates/cmux-rd-host/src/browser_location.rs).
//
// A tab gets positions only after the person allowed its page (or cmux's site store answered for them):
// cmux_shim_permission_continue opens that tab's session in the worker with a single-use consent before
// Chromium hears the Allow, and the tab's close ends it. Chromium's watch is process wide; the worker
// refuses it (permission denied) while no session is open, and stops CoreLocation with the last one.
//
// Threads: every call here runs on the UI thread (the fork's handler, the worker's lines posted by
// shim_capture.mm, the permission answer, the tab's close), so this state has no lock. The fork's
// location calls take any thread.

#include <cmath>
#include <set>
#include <string>

#include "include/cef_values.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

// The fork's API version with external location (CMUX-API.md).
constexpr int kExternalLocationApi = 42;

// LocationSystemPermissionStatus as cmux_geolocation_permission takes it.
constexpr int kNotDetermined = 0;
constexpr int kDenied = 1;
// cmux_geolocation_error codes.
constexpr int kPositionUnavailable = 2;

struct PageLocation {
  // The host asked for the helper's location before CefInitialize (and the fork has the API).
  bool requested = false;
  // CefInitialize came: the fork read its handler (or Chromium's own source) for good.
  bool started = false;
  // ForgetLocation ran: nothing reaches the fork or the worker any more.
  bool forgotten = false;
  // Tabs with an open session in the worker.
  std::set<int> sessions;
  // Chromium watches, and how.
  bool watching = false;
  bool high_accuracy = false;
  // Chromium asked for the system permission while no session was open: asked once one opens.
  bool permission_wanted = false;
};

PageLocation& state() {
  static auto* value = new PageLocation();
  return *value;
}

bool Supported() {
  const ForkApi& api = fork_api();
  return api.version >= kExternalLocationApi && api.set_geolocation_handler && api.geolocation_permission &&
         api.geolocation_position && api.geolocation_error;
}

bool Live() {
  return state().requested && !state().forgotten && !CaptureShuttingDown();
}

void ReportError(int code, const char* message) {
  if (Live()) fork_api().geolocation_error(code, message);
}

void RequestPermission(void*) {
  PageLocation& s = state();
  if (!Live()) return;
  // macOS's prompt comes from the worker only for a page the person allowed: asked once a session opens.
  if (s.sessions.empty() || !SendToCaptureWorker("{\"request_permission\":{\"kind\":\"location\"}}")) {
    s.permission_wanted = true;
  }
}

std::string WatchLine(bool high_accuracy) {
  return std::string("{\"location_watch\":{\"high_accuracy\":") + (high_accuracy ? "true" : "false") + "}}";
}

void StartWatching(void*, int high_accuracy) {
  PageLocation& s = state();
  if (!Live()) return;
  s.watching = true;
  s.high_accuracy = high_accuracy != 0;
  // The worker answers a watch with no session as a denial; with no worker there is no position.
  if (!SendToCaptureWorker(WatchLine(s.high_accuracy))) {
    ReportError(kPositionUnavailable, "the location helper is not running");
  }
}

void StopWatching(void*) {
  PageLocation& s = state();
  if (!Live()) return;
  s.watching = false;
  SendToCaptureWorker("{\"location_unwatch\":{}}");
}

const ForkGeolocationHandler& Handler() {
  // No settings pane of cmux's own: the host's notice opens System Settings for the helper.
  static const ForkGeolocationHandler handler = {&RequestPermission, &StartWatching, &StopWatching, nullptr};
  return handler;
}

double Number(CefRefPtr<CefDictionaryValue> body, const char* key, double missing) {
  switch (body->GetType(key)) {
    case VTYPE_INT: return body->GetInt(key);
    case VTYPE_DOUBLE: return body->GetDouble(key);
    default: return missing;
  }
}

}  // namespace

bool LocationInHelper() {
  return state().requested;
}

void InstallExternalLocation() {
  state().started = true;
  if (state().requested) fork_api().set_geolocation_handler(&Handler(), nullptr);
}

bool AllowPageLocation(int browser_id, const std::string& origin) {
  PageLocation& s = state();
  if (!Live() || !OpenLocationInCaptureWorker(browser_id, origin)) return false;
  s.sessions.insert(browser_id);
  if (s.permission_wanted && SendToCaptureWorker("{\"request_permission\":{\"kind\":\"location\"}}")) {
    s.permission_wanted = false;
  }
  return true;
}

void LocationLine(CefRefPtr<CefDictionaryValue> line) {
  if (!Live()) return;
  const ForkApi& api = fork_api();
  if (CefRefPtr<CefDictionaryValue> body = line->GetDictionary("location")) {
    // Location Services off for the whole Mac reads as denied, as Chromium's own source has it.
    const int status = static_cast<int>(Number(body, "status", kNotDetermined));
    const bool services = body->GetType("services") != VTYPE_BOOL || body->GetBool("services");
    api.geolocation_permission(services ? status : kDenied);
  } else if (CefRefPtr<CefDictionaryValue> fix = line->GetDictionary("position")) {
    // An unknown altitude is null in the line and any non-finite value for the fork.
    api.geolocation_position(Number(fix, "latitude", NAN), Number(fix, "longitude", NAN), Number(fix, "accuracy", -1),
                             Number(fix, "altitude", NAN), Number(fix, "altitude_accuracy", -1),
                             Number(fix, "heading", -1), Number(fix, "speed", -1), Number(fix, "timestamp_ms", 0));
  } else if (CefRefPtr<CefDictionaryValue> error = line->GetDictionary("location_error")) {
    api.geolocation_error(static_cast<int>(Number(error, "code", kPositionUnavailable)),
                          error->GetString("message").ToString().c_str());
  }
}

void LocationWorkerGone() {
  PageLocation& s = state();
  // Its sessions ended with it: a page asks again (and the person's Allow opens a session in a new worker).
  s.sessions.clear();
  if (!Live()) return;
  if (s.watching) ReportError(kPositionUnavailable, "the location helper ended");
  fork_api().geolocation_permission(kNotDetermined);
}

void ForgetPageLocation(int browser_id) {
  PageLocation& s = state();
  if (s.sessions.erase(browser_id) && Live()) {
    SendToCaptureWorker("{\"location_close\":{\"browser\":" + std::to_string(browser_id) + "}}");
  }
}

void ForgetLocation() {
  // The fork keeps its handler through CefShutdown; from here it does nothing, and the worker ends with
  // ForgetCaptures (its channel closes).
  state().forgotten = true;
  state().sessions.clear();
}

}  // namespace cmux_shim

using namespace cmux_shim;

extern "C" {

int cmux_shim_capture_use_helper_location(void) {
  // Only before Chromium starts: the fork reads its handler then.
  if (!Supported() || state().started || CaptureShuttingDown()) return 0;
  state().requested = true;
  return 1;
}

}  // extern "C"
