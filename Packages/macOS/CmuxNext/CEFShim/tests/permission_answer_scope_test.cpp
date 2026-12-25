// Checks cmux_shim::PermissionAnswerScope against a model of Chromium's permission flow
// (scripts/cmux-next/test-permission-prompt-policy-cpp.sh).
//
// cmux NIGHTLY crashed joining a Google Meet call (2026-12-14, EXC_BREAKPOINT on CrBrowserMain
// under cmux_shim_permission_continue): Meet asks through Chromium's permission element, whose
// Accept shows a follow-up view of the same requests from inside that Accept. The host allowed
// the follow-up too, and the second Accept ran the requests' spent one-shot callbacks (a CHECK).
// The model below does what Chromium 159 does: PermissionRequestManager::Accept grants every
// request, then AdvanceOrFinalizeEmbeddedPromptFlow calls RecreateView, which reaches the shim's
// OnShowPermissionPrompt synchronously; CEF runs a callback continued during
// OnShowPermissionPrompt as a posted task.
#include <deque>
#include <functional>
#include <iostream>
#include <map>
#include <vector>

#include "../src/permission_answer_scope.h"

using cmux_shim::PermissionAnswerScope;
using cmux_shim::ShownPromptAnswer;

namespace {

int failures = 0;

void Expect(bool ok, const char* what) {
  if (!ok) {
    ++failures;
    std::cerr << "FAIL: " << what << "\n";
  }
}

enum class Result { kAccept, kDeny, kIgnore };

// The UI thread's task queue (CEF_POST_TASK).
std::deque<std::function<void()>> tasks;
void Drain() {
  while (!tasks.empty()) {
    auto task = std::move(tasks.front());
    tasks.pop_front();
    task();
  }
}

// One Chromium PermissionRequest: its decided callback runs once (PermissionGranted and
// PermissionDenied move it out; a second run is the CHECK that crashed).
struct Request {
  bool decided = false;
  int spent_runs = 0;
  void Decide() {
    if (decided) ++spent_runs;
    decided = true;
  }
};

// One tab's PermissionRequestManager.
struct Manager {
  int browser_id;
  bool permission_element;  // the request came from <permission>: a granted prompt shows a follow-up
  std::vector<Request> requests{Request{}, Request{}};  // camera and microphone
  bool follow_up_shown = false;
  bool finalized = false;
  std::function<void(Manager&, int prompt_id)> show;  // the shim's OnShowPermissionPrompt
  int prompts_shown = 0;

  void ShowPrompt() { show(*this, ++prompts_shown); }
  void Accept() {
    for (auto& r : requests) r.Decide();
    if (permission_element && !follow_up_shown) {
      follow_up_shown = true;
      ShowPrompt();  // RecreateView, inside this Accept
      return;
    }
    finalized = true;
  }
  void Deny() {
    for (auto& r : requests) r.Decide();
    finalized = true;
  }
  void Ignore() { finalized = true; }  // Cancelled: a no-op on decided requests
  int SpentRuns() const {
    int n = 0;
    for (const auto& r : requests) n += r.spent_runs;
    return n;
  }
};

void Notify(Manager& m, Result r) {
  switch (r) {
    case Result::kAccept: m.Accept(); break;
    case Result::kDeny: m.Deny(); break;
    case Result::kIgnore: m.Ignore(); break;
  }
}

// The shim's side, as shim_permissions.mm does it: waiting prompts by token; continue takes a
// token once; a prompt shown while its tab's answer runs is ignored (posted, as CEF does).
struct Shim {
  bool use_scope = true;
  struct Waiting {
    Manager* manager;
  };
  std::map<int, Waiting> waiting;
  std::vector<int> asked;  // tokens the host was asked about

  void OnShow(Manager& m, int prompt_id) {
    if (use_scope && PermissionAnswerScope::AnswerForShown(m.browser_id) == ShownPromptAnswer::kIgnore) {
      Manager* mp = &m;
      tasks.push_back([mp] { Notify(*mp, Result::kIgnore); });
      return;
    }
    waiting[prompt_id] = {&m};
    asked.push_back(prompt_id);
  }
  void OnDismiss(int prompt_id) { waiting.erase(prompt_id); }
  int Continue(int token, Result r) {
    auto it = waiting.find(token);
    if (it == waiting.end()) return 0;
    Manager* m = it->second.manager;
    waiting.erase(it);
    PermissionAnswerScope answering(m->browser_id);
    Notify(*m, r);  // safe_to_run_sync: runs now
    return 1;
  }
};

Manager MakeTab(int browser_id, bool permission_element, Shim& shim) {
  Manager m{browser_id, permission_element};
  m.show = [&shim](Manager& mm, int id) { shim.OnShow(mm, id); };
  return m;
}

// The host answers every question it is asked with Allow (the site was allowed before).
void HostAllowsEverything(Shim& shim) {
  for (size_t i = 0; i < shim.asked.size(); ++i) {
    const int token = shim.asked[i];
    tasks.push_back([&shim, token] { shim.Continue(token, Result::kAccept); });
    Drain();
  }
}

void MeetCallBeforeTheFix() {
  Shim shim;
  shim.use_scope = false;
  Manager meet = MakeTab(7, /*permission_element=*/true, shim);
  meet.ShowPrompt();
  HostAllowsEverything(shim);
  Expect(shim.asked.size() == 2, "before: the follow-up view reached the host as a new question");
  Expect(meet.SpentRuns() == 2, "before: the second Allow ran the camera's and microphone's spent callbacks");
}

void MeetCallAllowed() {
  Shim shim;
  Manager meet = MakeTab(7, true, shim);
  meet.ShowPrompt();
  HostAllowsEverything(shim);
  Expect(shim.asked.size() == 1, "the follow-up view never reaches the host");
  Expect(meet.SpentRuns() == 0, "no request is decided twice");
  Expect(meet.finalized, "the follow-up is ignored, so Chromium finalizes and the page gets its grant");
  Expect(shim.waiting.empty(), "nothing left waiting");
}

void MeetCallDenied() {
  Shim shim;
  Manager meet = MakeTab(7, true, shim);
  meet.ShowPrompt();
  Expect(shim.Continue(1, Result::kDeny) == 1, "deny answers");
  Drain();
  Expect(meet.SpentRuns() == 0 && meet.finalized, "a denied prompt has no follow-up");
}

void ContinueTwice() {
  Shim shim;
  Manager tab = MakeTab(3, false, shim);
  tab.ShowPrompt();
  Expect(shim.Continue(1, Result::kAccept) == 1, "first continue answers");
  Expect(shim.Continue(1, Result::kAccept) == 0, "second continue of one token is refused");
  Expect(shim.Continue(1, Result::kDeny) == 0, "a deny after the allow is refused");
  Expect(tab.SpentRuns() == 0 && tab.finalized, "decided once");
}

void ContinueAfterDismiss() {
  Shim shim;
  Manager tab = MakeTab(3, false, shim);
  tab.ShowPrompt();
  shim.OnDismiss(1);  // navigation or tab close ended it
  Expect(shim.Continue(1, Result::kAccept) == 0, "continue after dismiss is refused");
  Expect(!tab.requests[0].decided, "Chromium's ended request is never decided");
}

void OtherTabDuringAnswer() {
  Shim shim;
  Manager a = MakeTab(1, false, shim);
  Manager b = MakeTab(2, false, shim);
  {
    PermissionAnswerScope answering(1);
    Expect(PermissionAnswerScope::AnswerForShown(2) == ShownPromptAnswer::kRoute,
           "another tab's prompt during an answer is a new question");
    Expect(PermissionAnswerScope::AnswerForShown(1) == ShownPromptAnswer::kIgnore, "the answered tab's is not");
    {
      PermissionAnswerScope nested(2);
      Expect(PermissionAnswerScope::AnswerForShown(2) == ShownPromptAnswer::kIgnore, "nested answer");
    }
    Expect(PermissionAnswerScope::AnswerForShown(1) == ShownPromptAnswer::kIgnore, "nesting restores the outer tab");
  }
  Expect(PermissionAnswerScope::AnswerForShown(1) == ShownPromptAnswer::kRoute, "after the answer, prompts route");
  Expect(PermissionAnswerScope::AnswerForShown(0) == ShownPromptAnswer::kRoute, "no browser: route");
  (void)a;
  (void)b;
}

}  // namespace

int main() {
  MeetCallBeforeTheFix();
  MeetCallAllowed();
  MeetCallDenied();
  ContinueTwice();
  ContinueAfterDismiss();
  OtherTabDuringAnswer();
  if (failures) {
    std::cerr << failures << " failure(s)\n";
    return 1;
  }
  std::cout << "permission answer scope: ok\n";
  return 0;
}
