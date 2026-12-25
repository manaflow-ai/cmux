// Which browser's permission answer the shim is running right now, so a prompt Chromium shows from
// inside that answer is known for what it is (shim_permissions.mm). No CEF dependency, so the test
// compiles it alone (scripts/cmux-next/test-permission-prompt-policy-cpp.sh).
//
// Chromium's permission element (<permission type="camera microphone">, what meet.google.com asks
// through) shows a follow-up view of the same requests from inside the Accept the shim sends:
// PermissionRequestManager::Accept grants each request (running its one-shot callback), then
// CurrentRequestsDecided -> AdvanceOrFinalizeEmbeddedPromptFlow -> RecreateView asks the
// prompt factory again, which reaches OnShowPermissionPrompt with a new prompt id while
// cmux_shim_permission_continue is still on the stack. The host asked about it like a new
// question; once the site was allowed, it answered Allow, and Accept ran the spent callbacks:
// OnceCallback's CHECK, EXC_BREAKPOINT on CrBrowserMain (cmux NIGHTLY 2.0.0-nightly.4939868744101,
// 2026-12-14, joining a Meet call; Chromium 159.0.8154.59 permission_request.cc
// PermissionRequest::PermissionGranted). Deny does the same. Ignore ends that view without
// deciding again: Chromium finalizes the requests and the page gets the grant it was given.
#pragma once

namespace cmux_shim {

// What the shim does with a prompt Chromium shows.
enum class ShownPromptAnswer {
  kRoute,   // a new question: the usual route (permission_prompt_policy.h)
  kIgnore,  // a view of requests the shim is answering right now: end it, never decide again
};

// UI thread. Set while the shim continues browser_id's prompt; nests.
class PermissionAnswerScope {
 public:
  explicit PermissionAnswerScope(int browser_id) : saved_(Current()) { Current() = browser_id; }
  ~PermissionAnswerScope() { Current() = saved_; }
  PermissionAnswerScope(const PermissionAnswerScope&) = delete;
  PermissionAnswerScope& operator=(const PermissionAnswerScope&) = delete;

  static ShownPromptAnswer AnswerForShown(int browser_id) {
    return browser_id != 0 && Current() == browser_id ? ShownPromptAnswer::kIgnore : ShownPromptAnswer::kRoute;
  }

 private:
  static int& Current() {
    static int browser_id = 0;
    return browser_id;
  }
  int saved_;
};

}  // namespace cmux_shim
