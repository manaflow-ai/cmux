// CEF subprocess (renderer, GPU, utility, plugin, alerts). The same binary is
// copied into every "<App> Helper (Kind).app" bundle by
// scripts/cmux-next/embed-cef.sh. It enters the sandbox before loading CEF.

#include <map>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_v8.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"
#include "command_line_apply.h"
#include "helper_signal_policy.h"
#include "page_call.h"
#include "page_scheme_registration.h"

namespace {

// The custom schemes, which every process must register the same way as the
// browser process (page_scheme_registration.h), and the quit-signal rule.
// Runs cmux page pushes (cmux_shim_page_call) in the renderer: the browser process sends their texts
// as bytes, and this decodes them and calls the push function here, not on the app's main thread
// (page_call.h).
class PageCallHandler : public CefRenderProcessHandler {
 public:
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefProcessId source,
                                CefRefPtr<CefProcessMessage> message) override {
    if (source != PID_BROWSER || message->GetName() != cmux_shim::kPageCallMessage) return false;
    CefRefPtr<CefListValue> args = message->GetArgumentList();
    const int id = args->GetSize() > 0 ? args->GetInt(0) : 0;
    const bool ran = args->GetSize() >= 3 && Run(frame, args->GetString(1), args->GetBinary(2));
    CefRefPtr<CefProcessMessage> done = CefProcessMessage::Create(cmux_shim::kPageCallDoneMessage);
    done->GetArgumentList()->SetInt(0, id);
    done->GetArgumentList()->SetBool(1, ran);
    frame->SendProcessMessage(PID_BROWSER, done);
    return true;
  }

  void OnContextReleased(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) override {
    auto found = frames_.find(frame->GetIdentifier().ToString());
    if (found != frames_.end() && found->second.context->IsSame(context)) frames_.erase(found);
  }

 private:
  // A main frame's context and the push functions compiled in it. Pages share a renderer, so one per frame.
  struct Frame {
    CefRefPtr<CefV8Context> context;
    std::map<std::string, CefRefPtr<CefV8Value>> functions;
  };

  // Calls `declaration` with the texts as one array argument in the frame's main world. One
  // function per declaration text and context, so a push compiles no new script (RFD 0062).
  bool Run(CefRefPtr<CefFrame> frame, const CefString& declaration, CefRefPtr<CefBinaryValue> packed) {
    if (!frame || !frame->IsMain() || !packed) return false;
    std::vector<uint8_t> bytes(packed->GetSize());
    if (!bytes.empty()) packed->GetData(bytes.data(), bytes.size(), 0);
    std::vector<std::string> texts;
    if (!cmux_shim::UnpackPageCallTexts(bytes.data(), bytes.size(), &texts)) return false;
    CefRefPtr<CefV8Context> context = frame->GetV8Context();
    if (!context || !context->Enter()) return false;
    Frame& kept = frames_[frame->GetIdentifier().ToString()];
    if (!kept.context || !kept.context->IsSame(context)) kept = Frame{context, {}};
    bool ran = false;
    CefRefPtr<CefV8Value> function = Function(kept, declaration);
    if (function) {
      CefRefPtr<CefV8Value> array = CefV8Value::CreateArray(static_cast<int>(texts.size()));
      for (size_t i = 0; i < texts.size(); ++i) array->SetValue(static_cast<int>(i), CefV8Value::CreateString(texts[i]));
      CefV8ValueList arguments{array};
      ran = function->ExecuteFunction(context->GetGlobal(), arguments) != nullptr;
    }
    context->Exit();
    return ran;
  }

  static CefRefPtr<CefV8Value> Function(Frame& frame, const CefString& declaration) {
    const std::string key = declaration.ToString();
    auto found = frame.functions.find(key);
    if (found != frame.functions.end()) return found->second;
    CefRefPtr<CefV8Value> value;
    CefRefPtr<CefV8Exception> exception;
    if (!frame.context->Eval("(" + key + ")", CefString(), 0, value, exception) || !value || !value->IsFunction()) {
      return nullptr;
    }
    // The bridge uses one declaration per push body, a handful per page.
    if (frame.functions.size() >= 32) frame.functions.clear();
    frame.functions.emplace(key, value);
    return value;
  }

  std::map<std::string, Frame> frames_;

  IMPLEMENT_REFCOUNTING(PageCallHandler);
};

class HelperApp : public CefApp {
 public:
  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return page_calls_; }

  // Runs in BasicStartupComplete, after Chromium reset this process's signals
  // to their defaults (content_main.cc SetupSignalHandlers), so the rule
  // stays: a quit signal from anyone but the browser (pkill or killall by
  // name, Ctrl-C to the app's group) no longer ends this helper before the
  // app, which made Chromium show "uBlock Origin has crashed" while the app
  // quit (helper_signal_policy.h).
  void OnBeforeCommandLineProcessing(const CefString&, CefRefPtr<CefCommandLine> command_line) override {
    cmux_shim::InstallHelperQuitSignalPolicy();
    cmux_shim::RestoreChildProcessTaskBatching(command_line);
  }

  void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    cmux_shim::RegisterCustomSchemes(registrar);
  }

 private:
  CefRefPtr<PageCallHandler> page_calls_ = new PageCallHandler();
  IMPLEMENT_REFCOUNTING(HelperApp);
};

}  // namespace

int main(int argc, char* argv[]) {
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }
  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefApp> app = new HelperApp();
  return CefExecuteProcess(main_args, app, nullptr);
}
