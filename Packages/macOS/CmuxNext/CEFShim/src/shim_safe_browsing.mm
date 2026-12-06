// Safe Browsing and HTTPS-First for Chromium tabs.
//
// Safe Browsing: unbranded CEF has no Google API key, so Chromium's own Safe
// Browsing service never gets its lists. The host looks pages up instead
// (SafeBrowsingService, hash prefixes only): a main-frame or subframe
// request of a tab to an http or https URL waits here (RV_CONTINUE_ASYNC)
// while the host decides, announced as CMUX_SHIM_SAFE_BROWSING_CHECK on the
// UI thread; cmux_shim_safe_browsing_answer continues it or cancels it. A
// cancelled main frame ends with OnLoadError (ERR_ABORTED), and the host
// shows its warning for that URL. Nothing waits while the host has it off.
//
// HTTPS-First ("Always use secure connections"): Chromium's own mode and its
// interstitial, set per profile from the host's setting
// (cmux_shim_set_https_first), on every profile now and on each new one in
// OnRequestContextInitialized.

#include <atomic>

#include "include/base/cef_callback.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_closure_task.h"
#include "safe_browsing_gate.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

std::atomic<bool> g_safe_browsing{false};
// 0 off, 1 public sites (Chromium's balanced mode), 2 all sites (strict).
std::atomic<int> g_https_first{1};

SafeBrowsingGate<CefRefPtr<CefCallback>>& gate() {
  // Never destroyed at exit (its callbacks would outlive CefShutdown);
  // ForgetSafeBrowsingHolds empties it before shutdown.
  static auto* gate = new SafeBrowsingGate<CefRefPtr<CefCallback>>();
  return *gate;
}

// Holds a document request for the host's verdict, after the inner handler
// (the Web Store's headers) had its turn.
class Hold : public CefResourceRequestHandler {
 public:
  Hold(CefRefPtr<CefResourceRequestHandler> inner, int browser_id, bool main_frame)
      : inner_(std::move(inner)), browser_id_(browser_id), main_frame_(main_frame) {}

  cef_return_value_t OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                          CefRefPtr<CefRequest> request, CefRefPtr<CefCallback> callback) override {
    if (inner_) {
      const cef_return_value_t inner = inner_->OnBeforeResourceLoad(browser, frame, request, callback);
      if (inner != RV_CONTINUE) return inner;
    }
    if (!g_safe_browsing.load()) return RV_CONTINUE;
    const std::string url = request->GetURL().ToString();
    const int token = gate().Hold(callback, browser_id_);
    CefPostTask(TID_UI, base::BindOnce(
                            [](int browser_id, int token, bool main_frame, std::string url) {
                              Emit(CMUX_SHIM_SAFE_BROWSING_CHECK, browser_id, token, main_frame ? 1 : 0, 0, url);
                            },
                            browser_id_, token, main_frame_, url));
    return RV_CONTINUE_ASYNC;
  }

  CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                                   CefRefPtr<CefRequest> request) override {
    return inner_ ? inner_->GetResourceHandler(browser, frame, request) : nullptr;
  }

 private:
  const CefRefPtr<CefResourceRequestHandler> inner_;
  const int browser_id_;
  const bool main_frame_;
  IMPLEMENT_REFCOUNTING(Hold);
};

void ApplyHttpsFirstTo(CefRefPtr<CefRequestContext> context, int mode) {
  if (!context) return;
  // Chromium reads strict before balanced: all sites sets only strict.
  const std::pair<const char*, bool> prefs[] = {
      {"https_only_mode_enabled", mode == 2},
      {"https_first_balanced_mode_enabled", mode == 1},
      {"https_first_mode_incognito_enabled", mode != 0},
  };
  for (const auto& [name, value] : prefs) {
    if (!context->CanSetPreference(name)) continue;
    CefRefPtr<CefValue> pref = CefValue::Create();
    pref->SetBool(value);
    CefString error;
    context->SetPreference(name, pref, error);
  }
}

}  // namespace

CefRefPtr<CefResourceRequestHandler> SafeBrowsingRequestHandler(CefRefPtr<CefBrowser> browser,
                                                                CefRefPtr<CefRequest> request,
                                                                CefRefPtr<CefResourceRequestHandler> inner) {
  if (!g_safe_browsing.load() || !browser || !request) return inner;
  const auto type = request->GetResourceType();
  if (type != RT_MAIN_FRAME && type != RT_SUB_FRAME) return inner;
  if (!SafeBrowsingChecksURL(request->GetURL().ToString())) return inner;
  return new Hold(inner, browser->GetIdentifier(), type == RT_MAIN_FRAME);
}

void ApplyHttpsFirst(CefRefPtr<CefRequestContext> context) {
  ApplyHttpsFirstTo(context, g_https_first.load());
}

void ForgetSafeBrowsingHolds() {
  // Disable holding BEFORE draining so no IO-thread OnBeforeResourceLoad can
  // insert a new CefCallback between ForgetSafeBrowsingHolds and CefShutdown.
  g_safe_browsing.store(false);
  for (auto& cb : gate().TakeAll()) {
    if (cb) cb->Cancel();
  }
}

void CancelSafeBrowsingHoldsForBrowser(int browser_id) {
  for (auto& cb : gate().TakeForBrowser(browser_id)) {
    if (cb) cb->Cancel();
  }
}

}  // namespace cmux_shim

using namespace cmux_shim;

extern "C" {

void cmux_shim_safe_browsing_set_enabled(int enabled) {
  g_safe_browsing.store(enabled != 0);
}

int cmux_shim_safe_browsing_answer(int token, int refuse) {
  CefRefPtr<CefCallback> callback;
  switch (gate().Take(token, refuse != 0, &callback)) {
    case SafeBrowsingGate<CefRefPtr<CefCallback>>::Answer::kUnknown:
      return 0;
    case SafeBrowsingGate<CefRefPtr<CefCallback>>::Answer::kContinue:
      callback->Continue();
      return 1;
    case SafeBrowsingGate<CefRefPtr<CefCallback>>::Answer::kRefuse:
      callback->Cancel();
      return 1;
  }
  return 0;
}

void cmux_shim_set_https_first(int mode) {
  const int clamped = mode < 0 ? 0 : (mode > 2 ? 2 : mode);
  g_https_first.store(clamped);
  ForEachRequestContext([clamped](CefRefPtr<CefRequestContext> context) { ApplyHttpsFirstTo(context, clamped); });
}

}  // extern "C"
