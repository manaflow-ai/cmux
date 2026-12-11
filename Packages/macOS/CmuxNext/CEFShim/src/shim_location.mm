// Pages' location in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md §7.2).
// Chromium runs in cmux's process, so its own CoreLocation source asks macOS for cmux's Location Services
// grant. With a fork that has the external location API (include/cef_cmux.h, API 42) and a host whose
// build has the helper (cmux_shim_capture_use_helper_location), the fork's location source is this file:
// Chromium's permission state and CoreLocationProvider run unchanged on the helper's worker, which runs
// CoreLocation under the helper's own grant (cmux-tui/crates/cmux-rd-host/src/browser_location.rs).
//
// A page gets positions only after the person allowed its site (or cmux's site store answered for them):
// cmux_shim_permission_continue opens that site's session in the worker with a single-use consent before
// Chromium hears the Allow. Chromium applies the Allow once, as a grant for the origin that serves every
// tab showing it until the last one closes or navigates away; the site's session lasts exactly as long
// (location_sessions.h). A grant whose site lost its session (the worker refused the open, was not
// running, or ended) is taken back, so the page's next use asks cmux again. Chromium's watch is process
// wide; the worker refuses it (permission denied) while no session is open, and stops CoreLocation with
// the last one.
//
// Threads: every call here runs on the UI thread (the fork's handler, the worker's lines posted by
// shim_capture.mm, the permission answer, the tab's commits and close), so this state has no lock. The
// fork's location calls take any thread.

#include <cmath>
#include <string>

#include "include/base/cef_callback.h"
#include "include/cef_task.h"
#include "include/cef_values.h"
#include "include/wrapper/cef_closure_task.h"
#include "location_sessions.h"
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
  // Each tab's site and the sites with a session in the worker.
  cmux_capture::LocationSessions sessions;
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

bool OpenSession(uint64_t id, int64_t browser, const std::string& origin) {
  return OpenLocationInCaptureWorker(id, browser, origin);
}

bool CloseSession(const std::string& origin) {
  return CloseLocationInCaptureWorker(origin);
}

// Takes back Chromium's one-time location grant of `origin` in the profile of each tab that shows it:
// with no session in the worker the page would get only denials, and Chromium would not ask cmux again
// while the grant lasts. Only an Allow is taken back (a site with a session again keeps its grant); a
// Block stays.
void RevokeGrant(const std::string& origin) {
  PageLocation& s = state();
  if (!Live() || origin.empty() || s.sessions.has(origin)) return;
  const CefString url(origin + "/");
  for (int64_t id : s.sessions.TabsOn(origin)) {
    CefRefPtr<CefBrowser> browser = BrowserById(static_cast<int>(id));
    CefRefPtr<CefRequestContext> context = browser ? browser->GetHost()->GetRequestContext() : nullptr;
    if (!context ||
        context->GetContentSetting(url, url, CEF_CONTENT_SETTING_TYPE_GEOLOCATION) != CEF_CONTENT_SETTING_VALUE_ALLOW) {
      continue;
    }
    context->SetContentSetting(url, url, CEF_CONTENT_SETTING_TYPE_GEOLOCATION, CEF_CONTENT_SETTING_VALUE_DEFAULT);
  }
}

void ReportError(int code, const char* message) {
  if (Live()) fork_api().geolocation_error(code, message);
}

void RequestPermission(void*) {
  PageLocation& s = state();
  if (!Live()) return;
  // macOS's prompt comes from the worker only for a page the person allowed: asked once a session opens.
  if (!s.sessions.any() || !SendToCaptureWorker("{\"request_permission\":{\"kind\":\"location\"}}")) {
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
  if (!Live() || !s.sessions.Allow(browser_id, origin, &OpenSession)) return false;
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
  } else if (CefRefPtr<CefDictionaryValue> refused = line->GetDictionary("location_refused")) {
    // A refused open (it has the request's id; others are the page's own denial): its site may have no
    // session now.
    if (refused->GetType("id") == VTYPE_INT || refused->GetType("id") == VTYPE_DOUBLE) {
      RevokeGrant(state().sessions.Refused(static_cast<uint64_t>(Number(refused, "id", 0))));
    }
  }
}

void RevokeUnservedLocation(const std::string& origin) {
  // After Chromium applied the Allow this answer gave (a later task on this thread).
  CefPostTask(TID_UI, base::BindOnce(&RevokeGrant, cmux_capture::LocationSessions::OriginOf(origin)));
}

void PageLocationNavigated(int browser_id, const std::string& url) {
  if (Live()) state().sessions.Navigated(browser_id, url, &CloseSession);
}

void LocationWorkerGone() {
  PageLocation& s = state();
  // Its sessions ended with it: their sites' grants are taken back, so a page asks again (and the person's
  // Allow opens a session in a new worker).
  for (const std::string& origin : s.sessions.Gone()) RevokeGrant(origin);
  if (!Live()) return;
  if (s.watching) ReportError(kPositionUnavailable, "the location helper ended");
  fork_api().geolocation_permission(kNotDetermined);
}

void ForgetPageLocation(int browser_id) {
  if (Live()) state().sessions.Closed(browser_id, &CloseSession);
}

void ForgetLocation() {
  // The fork keeps its handler through CefShutdown; from here it does nothing, and the worker ends with
  // ForgetCaptures (its channel closes).
  state().forgotten = true;
  state().sessions = cmux_capture::LocationSessions();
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
