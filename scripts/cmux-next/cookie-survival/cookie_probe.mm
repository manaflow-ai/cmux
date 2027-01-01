// One cmux-shaped Chromium process for the CEF cookie survival gate (scripts/cmux-next/cookie-survival/).
//
// Built by build_probe.sh against one CEF engine (the pin before and after a roll), as an app bundle whose
// Info.plist carries the app's CFBundleIdentifier and CrProductDirName, because Chromium reads its Safe Storage
// key choice from those (#75865 lost every cookie on that: CEFSafeStorageKeyTag.swift). The same executable is
// the bundle's helper (a `--type=` argument). It sets the storage the app sets: root_cache_path, one request
// context per profile at <root>/Profile-<uuid>, persist_session_cookies off, cmux's own keychain item through
// the fork's cmux_set_keychain_item. It never touches a real profile: the harness gives it a temp HOME.
//
//   cookie-probe --root=DIR --profile=DIR --keychain-account=BUNDLE [--load=URL]... [--password=URL|USER|PASS]
//                [--report=FILE] [--late=URL] [--hang] [--hold=SECONDS] [--log=FILE] [--switch=NAME[=VALUE]]...
//                [--mock-keychain] [--timeout=SECONDS]
// Steps, in order: load each --load URL (main frame and its subframes), import --password, FlushStore, print
// "FLUSHED"; then --late (load, print "LATE_SET", no flush), --report (every cookie with its value, the
// partitioned list where the fork has it, every saved sign-in's password), --hold, and a clean quit unless --hang
// (the harness kills it: the crash variant). Exit 0 done, 2 usage, 3 CEF did not start, 4 a step timed out.

#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#include <functional>
#include <string>
#include <thread>
#include <vector>

#include "include/base/cef_callback.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_request_handler.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_library_loader.h"

@interface ProbeApplication : NSApplication <CefAppProtocol> {
  BOOL _handlingSendEvent;
}
@end

@implementation ProbeApplication
- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}
- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
@end

namespace {

struct PasswordEntry {
  std::string url, realm, user, pass;
  int64_t created;
};

typedef struct {
  const char* url;
  size_t url_length;
  const char* signon_realm;
  size_t signon_realm_length;
  const char* username;
  size_t username_length;
  const char* password;
  size_t password_length;
  int64_t created;
} fork_password_entry;

using ImportDone = void (*)(void*, int, int, int, int);
using ImportFn = int (*)(const char*, const fork_password_entry*, int, ImportDone, void*);
using JsonDone = void (*)(void*, const char*);
using ListFn = int (*)(const char*, JsonDone, void*);
using RevealDone = void (*)(void*, const char*, size_t);
using RevealFn = int (*)(const char*, const char*, RevealDone, void*);
using KeychainFn = int (*)(const char*, const char*);

struct Options {
  std::string root, profile, account, report, late, log;
  std::vector<std::string> loads, switches;
  std::vector<PasswordEntry> passwords;
  bool hang = false;
  bool mock_keychain = false;  // Chromium's mock keychain, where no disposable keychain is usable (harness.py)
  int hold = 0;
} g;

std::string g_report;  // JSON body being built
int g_fork_api = 0;
CefRefPtr<CefRequestContext> g_context;
CefRefPtr<CefBrowser> g_browser;
std::vector<std::string> g_pending;  // what the probe is waiting on, for a timeout message

void* g_engine = nullptr;  // the framework's handle: cef_load_library opens it RTLD_LOCAL, so RTLD_DEFAULT misses it

void* Sym(const char* name) {
  return g_engine ? dlsym(g_engine, name) : nullptr;
}

void Say(const std::string& line) {
  printf("%s\n", line.c_str());
  fflush(stdout);
}

std::string Escape(const std::string& s) {
  std::string out;
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if (c < 0x20) {
      char buf[8];
      snprintf(buf, sizeof buf, "\\u%04x", c);
      out += buf;
    } else {
      out += c;
    }
  }
  return out;
}

std::string Arg(const std::string& arg, const char* name) {
  std::string prefix = std::string("--") + name + "=";
  return arg.rfind(prefix, 0) == 0 ? arg.substr(prefix.size()) : std::string();
}

void Next();

class Client : public CefClient, public CefLoadHandler, public CefRenderHandler, public CefLifeSpanHandler,
               public CefRequestHandler {
 public:
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus status, int code,
                                 const CefString& text) override {
    Say("RENDERER_GONE " + std::to_string(static_cast<int>(status)) + " " + std::to_string(code) + " " + text.ToString());
  }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

  void GetViewRect(CefRefPtr<CefBrowser>, CefRect& rect) override { rect = CefRect(0, 0, 800, 600); }
  void OnPaint(CefRefPtr<CefBrowser>, PaintElementType, const RectList&, const void*, int, int) override {}

  // The first step runs once about:blank has loaded, so no load of ours races Chromium's first navigation.
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override { g_browser = browser; }
  void OnBeforeClose(CefRefPtr<CefBrowser>) override {
    g_browser = nullptr;
    CefQuitMessageLoop();
  }
  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool isLoading, bool, bool) override {
    if (isLoading || !waiting_) return;
    waiting_ = false;
    // Subframes (the partitioned cookie's third-party frame) are done when the page stops loading; the cookie
    // store has every Set-Cookie of a response before the renderer sees it.
    CefPostDelayedTask(TID_UI, base::BindOnce(&Next), 300);
  }
  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, ErrorCode code, const CefString& text,
                   const CefString& url) override {
    Say(std::string("LOAD_ERROR ") + (frame->IsMain() ? "main " : "sub ") + std::to_string(static_cast<int>(code)) + " " + text.ToString() + " " + url.ToString());
  }
  void Load(const std::string& url) {
    waiting_ = true;
    g_browser->GetMainFrame()->LoadURL(url);
  }

 private:
  bool waiting_ = true;
  IMPLEMENT_REFCOUNTING(Client);
};

CefRefPtr<Client> g_client;

class Done : public CefCompletionCallback {
 public:
  explicit Done(base::OnceClosure then) : then_(std::move(then)) {}
  void OnComplete() override { CefPostTask(TID_UI, std::move(then_)); }

 private:
  base::OnceClosure then_;
  IMPLEMENT_REFCOUNTING(Done);
};

class Visitor : public CefCookieVisitor {
 public:
  explicit Visitor(base::OnceClosure then) : then_(std::move(then)) {}
  ~Visitor() override {
    g_report += "\"cookies\":[" + rows_ + "],";
    CefPostTask(TID_UI, std::move(then_));
  }
  bool Visit(const CefCookie& c, int, int, bool&) override {
    if (!rows_.empty()) rows_ += ",";
    rows_ += "{\"name\":\"" + Escape(CefString(&c.name).ToString()) + "\",\"value\":\"" +
             Escape(CefString(&c.value).ToString()) + "\",\"domain\":\"" + Escape(CefString(&c.domain).ToString()) +
             "\",\"path\":\"" + Escape(CefString(&c.path).ToString()) + "\",\"secure\":" +
             (c.secure ? "true" : "false") + ",\"httponly\":" + (c.httponly ? "true" : "false") +
             ",\"has_expires\":" + (c.has_expires ? "true" : "false") +
             ",\"same_site\":" + std::to_string(static_cast<int>(c.same_site)) + "}";
    return true;
  }

 private:
  std::string rows_;
  base::OnceClosure then_;
  IMPLEMENT_REFCOUNTING(Visitor);
};

// The steps, as a list the UI thread walks: each ends by calling Next().
std::vector<std::function<void()>> g_steps;
size_t g_step = 0;

void Next() {
  if (g_step >= g_steps.size()) return;
  auto step = g_steps[g_step++];
  step();
}

void Quit() {
  if (g_browser) {
    g_browser->GetHost()->CloseBrowser(true);
    // A window Chromium opened itself (a second instance's launch forwarded through the process singleton opens a
    // new tab here) keeps the loop going after ours closes: end the loop anyway.
    CefPostDelayedTask(TID_UI, base::BindOnce([] { CefQuitMessageLoop(); }), 5000);
  } else {
    CefQuitMessageLoop();
  }
}

std::vector<std::string> g_ids;
size_t g_reveal = 0;
std::string g_revealed;

void RevealNext();

void OnReveal(void*, const char* password, size_t length) {
  if (!g_revealed.empty()) g_revealed += ",";
  g_revealed += "{\"id\":\"" + Escape(g_ids[g_reveal]) + "\",\"password\":" +
                (password ? "\"" + Escape(std::string(password, length)) + "\"" : std::string("null")) + "}";
  g_reveal++;
  CefPostTask(TID_UI, base::BindOnce(&RevealNext));
}

void RevealNext() {
  auto reveal = reinterpret_cast<RevealFn>(Sym("cmux_password_reveal"));
  if (g_reveal >= g_ids.size() || !reveal) {
    g_report += "\"revealed\":[" + g_revealed + "],";
    Next();
    return;
  }
  if (!reveal(g.profile.c_str(), g_ids[g_reveal].c_str(), &OnReveal, nullptr)) OnReveal(nullptr, nullptr, 0);
}

void OnPasswordList(void*, const char* json) {
  std::string text = json ? json : "";
  g_report += "\"password_list\":" + (json ? text : std::string("null")) + ",";
  // Every "id":"..." of the passwords array (the fork writes "exceptions" first, then "passwords").
  size_t start = text.find("\"passwords\"");
  std::string passwords = start == std::string::npos ? std::string() : text.substr(start);
  size_t at = 0;
  while ((at = passwords.find("\"id\":\"", at)) != std::string::npos) {
    at += 6;
    size_t close = passwords.find('"', at);
    if (close == std::string::npos) break;
    g_ids.push_back(passwords.substr(at, close - at));
    at = close;
  }
  CefPostTask(TID_UI, base::BindOnce(&RevealNext));
}

void OnPartitioned(void*, const char* json) {
  g_report += std::string("\"partitioned\":") + (json ? json : "null") + ",";
  CefPostTask(TID_UI, base::BindOnce(&Next));
}

void OnImported(void*, int added, int duplicate, int conflict, int rejected) {
  Say("PASSWORDS added=" + std::to_string(added) + " duplicate=" + std::to_string(duplicate) +
      " conflict=" + std::to_string(conflict) + " rejected=" + std::to_string(rejected));
  CefPostTask(TID_UI, base::BindOnce(&Next));
}

void BuildSteps() {
  g_steps.push_back([] {  // the browser exists: OnAfterCreated
    Say("STARTED fork_api=" + std::to_string(g_fork_api));
    Next();
  });
  for (const auto& url : g.loads) {
    g_steps.push_back([url] {
      g_pending = {"load " + url};
      g_client->Load(url);
    });
  }
  if (!g.passwords.empty()) {
    g_steps.push_back([] {
      auto import = reinterpret_cast<ImportFn>(Sym("cmux_password_import"));
      if (!import) {
        Say("PASSWORDS unavailable");
        Next();
        return;
      }
      static std::vector<fork_password_entry> entries;
      entries.clear();
      for (const auto& p : g.passwords) {
        entries.push_back({p.url.c_str(), p.url.size(), p.realm.c_str(), p.realm.size(), p.user.c_str(),
                           p.user.size(), p.pass.c_str(), p.pass.size(), 0});
      }
      g_pending = {"password import"};
      if (!import(g.profile.c_str(), entries.data(), static_cast<int>(entries.size()), &OnImported, nullptr)) {
        Say("PASSWORDS refused");
        Next();
      }
    });
  }
  g_steps.push_back([] {
    g_pending = {"flush"};
    g_context->GetCookieManager(nullptr)->FlushStore(new Done(base::BindOnce([] {
      Say("FLUSHED");
      Next();
    })));
  });
  if (!g.late.empty()) {
    g_steps.push_back([] {
      g_pending = {"late load"};
      g_client->Load(g.late);
    });
    g_steps.push_back([] {
      Say("LATE_SET");
      Next();
    });
  }
  if (g.hang) {
    g_steps.push_back([] { Say("HANGING"); });  // the harness kills this process now
    return;
  }
  if (!g.report.empty()) {
    g_steps.push_back([] {
      g_pending = {"cookie list"};
      if (!g_context->GetCookieManager(nullptr)->VisitAllCookies(new Visitor(base::BindOnce(&Next)))) {
        g_report += "\"cookies\":null,";
        Next();
      }
    });
    g_steps.push_back([] {
      auto list = reinterpret_cast<ListFn>(Sym("cmux_list_partitioned_cookies"));
      g_pending = {"partitioned list"};
      if (!list || !list(g.profile.c_str(), &OnPartitioned, nullptr)) OnPartitioned(nullptr, nullptr);
    });
    g_steps.push_back([] {
      auto list = reinterpret_cast<ListFn>(Sym("cmux_password_list"));
      g_pending = {"password list"};
      if (!list || !list(g.profile.c_str(), &OnPasswordList, nullptr)) {
        g_report += "\"password_list\":null,\"revealed\":[],";
        Next();
      }
    });
    g_steps.push_back([] {
      g_report += "\"fork_api\":" + std::to_string(g_fork_api) + "}";
      FILE* f = fopen(g.report.c_str(), "w");
      if (f) {
        fputs(("{" + g_report).c_str(), f);
        fclose(f);
      }
      Say("REPORTED");
      Next();
    });
  }
  if (g.hold > 0) {
    g_steps.push_back([] {
      Say("HOLDING");
      CefPostDelayedTask(TID_UI, base::BindOnce(&Next), g.hold * 1000);
    });
  }
  g_steps.push_back([] {
    Say("QUITTING");
    Quit();
  });
}

class App : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnBeforeCommandLineProcessing(const CefString& type, CefRefPtr<CefCommandLine> line) override {
    if (!type.empty()) return;
    for (const auto& s : g.switches) {
      size_t eq = s.find('=');
      if (eq == std::string::npos) {
        line->AppendSwitch(s);
        continue;
      }
      std::string name = s.substr(0, eq), value = s.substr(eq + 1);
      // A feature list joins the one CEF set (CEF's own disable-features keep the GPU process usable), as the
      // shim's command_line_apply.h does.
      if ((name == "disable-features" || name == "enable-features") && line->HasSwitch(name)) {
        std::string have = line->GetSwitchValue(name).ToString();
        if (!have.empty()) value = have + "," + value;
      }
      line->AppendSwitchWithValue(name, value);
    }
  }
  void OnContextInitialized() override {
    CefRequestContextSettings settings;
    CefString(&settings.cache_path) = g.profile;
    settings.persist_session_cookies = false;  // as the app's RequestContextFor
    g_context = CefRequestContext::CreateContext(settings, nullptr);
    BuildSteps();
    g_client = new Client();
    CefWindowInfo info;
    info.SetAsWindowless(nullptr);
    CefBrowserSettings browser_settings;
    browser_settings.windowless_frame_rate = 5;
    g_pending = {"browser"};
    CefBrowserHost::CreateBrowser(info, g_client.get(), "about:blank", browser_settings, nullptr, g_context);
  }

 private:
  IMPLEMENT_REFCOUNTING(App);
};

void Watchdog(int seconds) {
  std::thread([seconds] {
    sleep(seconds);
    std::string what = g_pending.empty() ? "?" : g_pending[0];
    Say("TIMEOUT " + what);
    _exit(4);
  }).detach();
}

}  // namespace

int main(int argc, char* argv[]) {
  for (int i = 1; i < argc; ++i) {
    if (strncmp(argv[i], "--type=", 7) == 0) {
      CefScopedLibraryLoader loader;
      if (!loader.LoadInHelper()) return 1;
      CefMainArgs main_args(argc, argv);
      return CefExecuteProcess(main_args, nullptr, nullptr);
    }
  }
  signal(SIGPIPE, SIG_IGN);
  int timeout = 120;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    std::string v;
    if (!(v = Arg(a, "root")).empty()) g.root = v;
    else if (!(v = Arg(a, "profile")).empty()) g.profile = v;
    else if (!(v = Arg(a, "keychain-account")).empty()) g.account = v;
    else if (!(v = Arg(a, "load")).empty()) g.loads.push_back(v);
    else if (!(v = Arg(a, "late")).empty()) g.late = v;
    else if (!(v = Arg(a, "report")).empty()) g.report = v;
    else if (!(v = Arg(a, "log")).empty()) g.log = v;
    else if (!(v = Arg(a, "switch")).empty()) g.switches.push_back(v);
    else if (!(v = Arg(a, "hold")).empty()) g.hold = atoi(v.c_str());
    else if (!(v = Arg(a, "timeout")).empty()) timeout = atoi(v.c_str());
    else if (!(v = Arg(a, "password")).empty()) {
      // URL|USER|PASS; the realm is the URL's origin plus "/".
      size_t a1 = v.find('|'), a2 = v.find('|', a1 + 1);
      if (a1 == std::string::npos || a2 == std::string::npos) return 2;
      PasswordEntry p{v.substr(0, a1), "", v.substr(a1 + 1, a2 - a1 - 1), v.substr(a2 + 1), 0};
      size_t slash = p.url.find('/', p.url.find("//") + 2);
      p.realm = p.url.substr(0, slash) + "/";
      g.passwords.push_back(p);
    } else if (a == "--hang") g.hang = true;
    else if (a == "--mock-keychain") g.mock_keychain = true;
    else {
      fprintf(stderr, "cookie-probe: unknown argument %s\n", a.c_str());
      return 2;
    }
  }
  if (g.root.empty() || g.profile.empty() || g.account.empty()) {
    fprintf(stderr, "cookie-probe: --root, --profile and --keychain-account are required\n");
    return 2;
  }
  @autoreleasepool {
    [ProbeApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  }
  CefScopedLibraryLoader loader;
  if (!loader.LoadInMain()) {
    Say("NO_ENGINE");
    return 3;
  }
  NSString* bundle = [[NSBundle mainBundle] bundlePath];
  const std::string framework =
      std::string([bundle UTF8String]) + "/Contents/Frameworks/Chromium Embedded Framework.framework";
  g_engine = dlopen((framework + "/Chromium Embedded Framework").c_str(), RTLD_LAZY | RTLD_NOLOAD);
  if (auto version = reinterpret_cast<int (*)()>(Sym("cmux_cef_api_version"))) g_fork_api = version();
  // cmux's own Safe Storage item, as CEFRuntime.applyKeychainItem: before CefInitialize, on its thread.
  auto set_item = reinterpret_cast<KeychainFn>(Sym("cmux_set_keychain_item"));
  const bool item = !g.mock_keychain && set_item && set_item("cmux Safe Storage", g.account.c_str()) == 1;
  Say(std::string("KEYCHAIN_ITEM ") + (g.mock_keychain ? "mock" : item ? "own" : "refused"));
  // What Chromium's GetDefaultUserDataDirectory reads (chrome_paths_mac.mm): Application Support and the outer
  // bundle's CrProductDirName. The harness compares their join with --root to predict the Safe Storage key.
  @autoreleasepool {
    NSArray* support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    id name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CrProductDirName"];
    Say(std::string("APP_SUPPORT ") + (support.count ? [support[0] UTF8String] : ""));
    Say(std::string("PRODUCT_DIR ") + ([name isKindOfClass:[NSString class]] ? [name UTF8String] : ""));
  }
  if (!item) g.switches.push_back("use-mock-keychain");
  Watchdog(timeout);

  std::string helper = std::string([bundle UTF8String]) + "/Contents/Frameworks/cookie-probe Helper.app/Contents/MacOS/cookie-probe Helper";
  CefSettings settings;
  settings.no_sandbox = true;
  settings.windowless_rendering_enabled = true;
  settings.persist_session_cookies = false;  // as cmux_shim_initialize
  CefString(&settings.main_bundle_path) = [bundle UTF8String];
  CefString(&settings.framework_dir_path) = framework;
  CefString(&settings.browser_subprocess_path) = helper;
  CefString(&settings.root_cache_path) = g.root;
  if (!g.log.empty()) {
    CefString(&settings.log_file) = g.log;
    settings.log_severity = LOGSEVERITY_INFO;
  }
  // No argv: the probe's own arguments are not Chromium switches (the shim passes none either).
  CefMainArgs main_args(0, nullptr);
  if (!CefInitialize(main_args, settings, new App(), nullptr)) {
    Say("CEF_INIT_FAILED");
    return 3;
  }
  CefRunMessageLoop();
  CefShutdown();
  Say("EXITED");
  return 0;
}
