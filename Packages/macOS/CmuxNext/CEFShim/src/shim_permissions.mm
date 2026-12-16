// Permission prompts (CefPermissionHandler). Chromium's own bubble anchors to
// a toolbar cmux never shows, so a request it would ask about waits until it
// times out. The kinds the host asks about in its prompt bar
// (kHostPermissions, clipboard alone, or notifications alone) go to the host as PERMISSION_PROMPT, answered
// with cmux_shim_permission_continue; every other kind keeps Chromium's default
// (permission_prompt_policy.h).
// Chromium persists Accept and Deny in its own content settings, except an Accept of location,
// camera or microphone while the helper serves location (shim_location.mm): the fork applies those
// once, and an allowed location opens the tab's session in the helper's worker first.

#include <map>
#include <string>
#include <vector>

#include "cmux_page_path.h"
#include "include/cef_permission_handler.h"
#include "permission_answer_scope.h"
#include "permission_prompt_policy.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

// permission_prompt_policy.h names CEF's bits without CEF's headers.
static_assert(kPermissionClipboard == CEF_PERMISSION_TYPE_CLIPBOARD, "clipboard bit");
static_assert(kPermissionGeolocation == CEF_PERMISSION_TYPE_GEOLOCATION, "geolocation bit");
static_assert(kPermissionNotifications == CEF_PERMISSION_TYPE_NOTIFICATIONS, "notifications bit");
static_assert(kPermissionCamera == CEF_PERMISSION_TYPE_CAMERA_STREAM, "camera bit");
static_assert(kPermissionMicrophone == CEF_PERMISSION_TYPE_MIC_STREAM, "microphone bit");
static_assert(kPermissionCameraPanTiltZoom == CEF_PERMISSION_TYPE_CAMERA_PAN_TILT_ZOOM, "camera pan-tilt-zoom bit");
#if defined(CEF_API_VERSION_15000) && CEF_API_ADDED(15000)
static_assert(kPermissionLocalNetworkAccess == CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS_DEPRECATED,
              "local network access deprecated bit");
#elif defined(CEF_API_VERSION_13600) && CEF_API_ADDED(13600)
static_assert(kPermissionLocalNetworkAccess == CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS, "local network access bit");
#endif
#if defined(CEF_API_VERSION_14500) && CEF_API_ADDED(14500)
static_assert(kPermissionLocalNetwork == CEF_PERMISSION_TYPE_LOCAL_NETWORK, "local network bit");
static_assert(kPermissionLoopbackNetwork == CEF_PERMISSION_TYPE_LOOPBACK_NETWORK, "loopback network bit");
#endif

// A waiting prompt: its callback, and what an Allow opens (a location session for the tab and origin).
struct PermissionPrompt {
  CefRefPtr<CefPermissionPromptCallback> callback;
  int browser_id = 0;
  std::string origin;
  uint32_t requested = 0;
};

// Waiting prompts by token (prompt id + 1), UI thread. Never destroyed at
// exit (its callbacks would outlive CefShutdown); ForgetPermissionPrompts
// empties it before shutdown.
std::map<int, PermissionPrompt>& prompts() {
  static auto* table = new std::map<int, PermissionPrompt>();
  return *table;
}

static_assert(kMediaDesktopAudioCapture == CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE, "desktop audio bit");
static_assert(kMediaDesktopVideoCapture == CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE, "desktop video bit");

// A waiting getDisplayMedia() by token, UI thread: the allowed bits and the callback. Tokens start
// above every permission-prompt token (those are below 0x7fffffff), so the two tables never clash.
struct DisplayCaptureRequest {
  uint32_t grant;
  CefRefPtr<CefMediaAccessCallback> callback;
  int browser_id;
  std::string origin;
};
std::map<int, DisplayCaptureRequest>& displayCaptures() {
  static auto* table = new std::map<int, DisplayCaptureRequest>();
  return *table;
}
int nextDisplayCaptureToken = 0x40000000;

int TokenOf(uint64_t prompt_id) {
  return static_cast<int>(prompt_id % 0x7fffffff) + 1;
}

class Handler : public CefPermissionHandler {
 public:
  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id, const CefString& requesting_origin,
                              uint32_t requested_permissions,
                              CefRefPtr<CefPermissionPromptCallback> callback) override {
    // Shown from inside the shim's own answer for this tab: a follow-up view of requests Chromium
    // just granted (the permission element, meet.google.com). Allow or Deny would decide them twice,
    // a CHECK; Ignore lets Chromium finalize them (permission_answer_scope.h). CEF runs it posted.
    if (browser && PermissionAnswerScope::AnswerForShown(browser->GetIdentifier()) == ShownPromptAnswer::kIgnore) {
      callback->Continue(CEF_PERMISSION_RESULT_IGNORE);
      return true;
    }
    // A cmux page reaching its own loopback daemon: granted at once (cmux_page_path.h).
    if (GrantsCmuxPageLocalNetwork(requesting_origin.ToString(), requested_permissions)) {
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
      return true;
    }
    switch (RoutePermissionPrompt(requested_permissions)) {
      case PermissionPromptRoute::kChromium:
        return false;
      case PermissionPromptRoute::kHost:
        break;
    }
    if (!browser) return false;
    const int token = TokenOf(prompt_id);
    prompts()[token] = {callback, browser->GetIdentifier(), requesting_origin.ToString(), requested_permissions};
    Emit(CMUX_SHIM_PERMISSION_PROMPT, browser->GetIdentifier(), token, requested_permissions, 0,
         requesting_origin.ToString());
    return true;
  }

  // getDisplayMedia(): the host asks in its prompt bar and answers with cmux_shim_permission_continue.
  // Every request ends: granted the desktop kinds it named, or cancelled (the page rejects with
  // NotAllowedError). Any other media request keeps Chromium's default.
  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame>,
                                      const CefString& requesting_origin, uint32_t requested_permissions,
                                      CefRefPtr<CefMediaAccessCallback> callback) override {
    if (!IsDisplayCaptureRequest(requested_permissions)) return false;
    if (!browser) {
      callback->Cancel();
      return true;
    }
    const int token = ++nextDisplayCaptureToken;
    displayCaptures()[token] = {DisplayCaptureGrant(requested_permissions), callback, browser->GetIdentifier(),
                                requesting_origin.ToString()};
    Emit(CMUX_SHIM_PERMISSION_PROMPT, browser->GetIdentifier(), token, kPermissionDisplayCapture, 0,
         requesting_origin.ToString());
    return true;
  }

  // Chromium ended the prompt itself (navigation, tab closed) or after the
  // host's answer: the host drops a question still showing.
  void OnDismissPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id,
                                 cef_permission_request_result_t) override {
    const int token = TokenOf(prompt_id);
    if (prompts().erase(token) == 0) return;
    Emit(CMUX_SHIM_PERMISSION_DISMISSED, browser ? browser->GetIdentifier() : 0, token);
  }

 private:
  IMPLEMENT_REFCOUNTING(Handler);
};

}  // namespace

CefRefPtr<CefPermissionHandler> PermissionHandler() {
  static CefRefPtr<CefPermissionHandler> handler = new Handler();
  return handler;
}

namespace {
// Waiting HTTP sign-ins by token, UI thread (never destroyed at exit, like prompts()).
std::map<int, CefRefPtr<CefAuthCallback>>& authPrompts() {
  static auto* table = new std::map<int, CefRefPtr<CefAuthCallback>>();
  return *table;
}
int nextAuthToken = 0;
}  // namespace

int AddAuthPrompt(CefRefPtr<CefAuthCallback> callback) {
  const int token = ++nextAuthToken;
  authPrompts()[token] = callback;
  return token;
}

int ContinueAuthPrompt(int token, const char* user, const char* password) {
  auto it = authPrompts().find(token);
  if (it == authPrompts().end()) return 0;
  CefRefPtr<CefAuthCallback> callback = it->second;
  authPrompts().erase(it);
  if (user) {
    callback->Continue(user, password ? password : "");
  } else {
    callback->Cancel();  // the server's 401 page loads
  }
  return 1;
}

void ForgetAuthPrompts() {
  for (auto& entry : authPrompts()) entry.second->Cancel();
  authPrompts().clear();
}

bool PeekDisplayCapture(int token, int* browser_id, std::string* origin) {
  auto it = displayCaptures().find(token);
  if (it == displayCaptures().end()) return false;
  *browser_id = it->second.browser_id;
  *origin = it->second.origin;
  return true;
}

bool ContinueDisplayCapture(int token, uint32_t grant) {
  auto it = displayCaptures().find(token);
  if (it == displayCaptures().end()) return false;
  DisplayCaptureRequest request = it->second;
  displayCaptures().erase(it);
  const uint32_t granted = request.grant & grant;
  if (granted) {
    request.callback->Continue(granted);
  } else {
    request.callback->Cancel();
  }
  return granted != 0;
}

void DropDisplayCaptures(int browser_id) {
  std::vector<int> dropped;
  for (auto it = displayCaptures().begin(); it != displayCaptures().end();) {
    if (it->second.browser_id != browser_id) {
      ++it;
      continue;
    }
    it->second.callback->Cancel();
    dropped.push_back(it->first);
    it = displayCaptures().erase(it);
  }
  // getDisplayMedia() has no OnDismissPermissionPrompt: the host hears it here.
  for (int token : dropped) Emit(CMUX_SHIM_PERMISSION_DISMISSED, browser_id, token);
}

void ForgetPermissionPrompts() {
  ForgetAuthPrompts();
  prompts().clear();
  for (auto& entry : displayCaptures()) entry.second.callback->Cancel();
  displayCaptures().clear();
}

}  // namespace cmux_shim

using namespace cmux_shim;

extern "C" {

int cmux_shim_auth_continue(int token, const char* user, const char* password) {
  return cmux_shim::ContinueAuthPrompt(token, user, password);
}

int cmux_shim_permission_continue(int prompt_token, int result) {
  auto capture = displayCaptures().find(prompt_token);
  if (capture != displayCaptures().end()) {
    DisplayCaptureRequest request = capture->second;
    displayCaptures().erase(capture);
    if (result == 1) {
      request.callback->Continue(request.grant);
    } else {
      request.callback->Cancel();  // never left pending: the page rejects
    }
    return 1;
  }
  auto it = prompts().find(prompt_token);
  if (it == prompts().end()) return 0;
  const PermissionPrompt prompt = it->second;
  CefRefPtr<CefPermissionPromptCallback> callback = prompt.callback;
  prompts().erase(it);
  // The helper serves location: an allowed page's site gets its session (and consent) before Chromium hears
  // the Allow. With no worker (the host starts it before it allows), Chromium's watch reports the position
  // unavailable (shim_location.mm) and the Allow, applied once, is taken back after (never a Deny Chromium
  // would keep), so the page's next use asks again.
  const bool unserved = result == 1 && (prompt.requested & kPermissionGeolocation) && LocationInHelper() &&
                        !AllowPageLocation(prompt.browser_id, prompt.origin);
  // Chromium decides synchronously here and may show this tab's next prompt before it returns.
  const PermissionAnswerScope answering(prompt.browser_id);
  switch (result) {
    case 1: callback->Continue(CEF_PERMISSION_RESULT_ACCEPT); break;
    case 2: callback->Continue(CEF_PERMISSION_RESULT_DENY); break;
    // No answer (the tab closed): never DISMISS, which Chromium counts toward
    // blocking the site for days (embargo). The request ends, unanswered,
    // when the page goes away.
    default: break;
  }
  if (unserved) RevokeUnservedLocation(prompt.origin);
  return 1;
}

}  // extern "C"
