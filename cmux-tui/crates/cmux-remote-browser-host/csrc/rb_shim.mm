// The CEF shim of the remote browser host (macOS). plans/cmux-next/
// remote-tab-r2.md: it owns every CEF type and exposes csrc/rb_shim.h. The
// CEF fork's remote presentation ABI (cmux_rp_*, include/cef_cmux.h, API 19)
// is bound by dlsym from the loaded framework, as the cmux app binds cmux_*.
// The embedder-test harness of the fork (tests/cmux_embedder, remote-*
// cases) runs the same calls and is the reference for this file.

#import <Cocoa/Cocoa.h>

#include <dlfcn.h>
#include <limits.h>
#include <stdlib.h>

#include <algorithm>
#include <cstring>
#include <strings.h>

#include <map>
#include <set>
#include <string>
#include <vector>

#include "include/base/cef_callback.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_find_handler.h"
#include "include/cef_frame_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_registration.h"
#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_sandbox_mac.h"
#include "include/cef_task.h"
#include "include/views/cef_browser_view.h"
#include "include/views/cef_window.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_library_loader.h"

#include "rb_shim.h"
// Self-contained copy of the app's switch filter (kept byte-identical to
// Packages/macOS/CmuxNext/CEFShim/src/command_line_{apply,switches}.h by
// scripts/cmux-next/test-shim-switches-cpp.sh so sparse-checkout publish
// builds and crate_tree hashes include every input): every sandbox-weakening
// switch is dropped, cmux's and the process's own.
#include "command_line_apply.h"

@interface RbShimApplication : NSApplication <CefAppProtocol> {
 @private
  BOOL handlingSendEvent_;
}
@end

@implementation RbShimApplication
- (BOOL)isHandlingSendEvent {
  return handlingSendEvent_;
}
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  handlingSendEvent_ = handlingSendEvent;
}
- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
@end

namespace {

rb_shim_callbacks_t g_cb = {};
bool g_external_begin_frames = false;
// rb_shim_quit closes every browser first: CefShutdown needs them closed.
bool g_quitting = false;

// --- the fork's cmux_rp_* exports (include/cef_cmux.h, API 19) -------------

using rp_frame_fn = void (*)(void*, int, const rb_frame_t*);
struct Rp {
  int (*api_version)() = nullptr;
  int (*is_active)() = nullptr;
  int (*set_screen)(int, int, double) = nullptr;
  int (*capture_start)(int, int, int, rp_frame_fn, void*) = nullptr;
  int (*capture_stop)(int) = nullptr;
  int (*capture_refresh)(int) = nullptr;
  void (*frame_release)(int64_t) = nullptr;
  int (*send_key)(int, int, const char*, const char*, const char*,
                  const char*, int, const char* const*, const char* const*,
                  int) = nullptr;
  int (*send_wheel)(int, double, double, double, double, int, int, int,
                    int) = nullptr;
  int (*send_pinch)(int, int, double, double, double) = nullptr;
  int (*begin_frame)(int, int64_t, void (*)(void*, int, int), void*) = nullptr;
  void (*set_needs_begin_frames_handler)(void (*)(void*, int, int),
                                         void*) = nullptr;
  void (*set_popup_menu_handler)(void (*)(void*, int, int64_t, int, int, int,
                                          int, const char*, int, int, int,
                                          double),
                                 void*) = nullptr;
  int (*popup_menu_result)(int64_t, const int*, int) = nullptr;
  // RP7 popup surfaces.
  void (*set_surface_handler)(void (*)(void*, int, int, int, int, int, int,
                                       int, int),
                              void*) = nullptr;
  int (*surface_capture_start)(int, int, int, rp_frame_fn, void*) = nullptr;
  int (*surface_send_mouse)(int, int, double, double, int, int,
                            int) = nullptr;
  int (*surface_close)(int) = nullptr;
  int (*surface_refresh)(int) = nullptr;  // API 21
  int (*set_active)(int, int) = nullptr;
  // RP5 text input state.
  int (*text_input_watch)(int,
                          void (*)(void*, int, int, const int*, int,
                                   const int*),
                          void*) = nullptr;
} g_rp;

// Resolves symlinks to a kernel-canonical path via POSIX realpath(3).
// Unlike NSString's -stringByResolvingSymlinksInPath, realpath preserves the
// /private prefix under /tmp and /var/tmp, which macOS Seatbelt subpath rules
// require. Returns empty on nil/unresolvable input.
std::string CanonicalPath(NSString* ns_path) {
  if (!ns_path) {
    return "";
  }
  const char* raw = [ns_path fileSystemRepresentation];
  if (!raw || raw[0] == '\0') {
    return "";
  }
  char resolved[PATH_MAX];
  if (!realpath(raw, resolved)) {
    return "";
  }
  return std::string(resolved);
}

bool BindRp(const std::string& framework_binary) {
  void* image = dlopen(framework_binary.c_str(), RTLD_NOLOAD | RTLD_LAZY);
  if (!image) {
    return false;
  }
#define BIND(field, name) \
  g_rp.field = reinterpret_cast<decltype(g_rp.field)>(dlsym(image, name))
  BIND(api_version, "cmux_cef_api_version");
  BIND(is_active, "cmux_rp_is_active");
  BIND(set_screen, "cmux_rp_set_screen");
  BIND(capture_start, "cmux_rp_capture_start");
  BIND(capture_stop, "cmux_rp_capture_stop");
  BIND(capture_refresh, "cmux_rp_capture_refresh");
  BIND(frame_release, "cmux_rp_frame_release");
  BIND(send_key, "cmux_rp_send_key");
  BIND(send_wheel, "cmux_rp_send_wheel");
  BIND(send_pinch, "cmux_rp_send_pinch");
  BIND(begin_frame, "cmux_rp_begin_frame");
  BIND(set_needs_begin_frames_handler,
       "cmux_rp_set_needs_begin_frames_handler");
  BIND(set_popup_menu_handler, "cmux_rp_set_popup_menu_handler");
  BIND(popup_menu_result, "cmux_rp_popup_menu_result");
  BIND(set_surface_handler, "cmux_rp_set_surface_handler");
  BIND(surface_capture_start, "cmux_rp_surface_capture_start");
  BIND(surface_send_mouse, "cmux_rp_surface_send_mouse");
  BIND(surface_close, "cmux_rp_surface_close");
  BIND(surface_refresh, "cmux_rp_surface_refresh");
  BIND(set_active, "cmux_rp_set_active");
  BIND(text_input_watch, "cmux_rp_text_input_watch");
#undef BIND
  return g_rp.api_version && g_rp.api_version() >= 19 && g_rp.is_active &&
         g_rp.capture_start && g_rp.frame_release && g_rp.send_key;
}

// --- browsers ----------------------------------------------------------------

std::map<int, CefRefPtr<CefBrowser>>& Browsers() {
  static std::map<int, CefRefPtr<CefBrowser>> browsers;
  return browsers;
}

CefRefPtr<CefBrowser> BrowserFor(int browser_id) {
  auto it = Browsers().find(browser_id);
  return it == Browsers().end() ? nullptr : it->second;
}

std::map<int, CefRefPtr<CefWindow>>& Windows() {
  static std::map<int, CefRefPtr<CefWindow>> windows;
  return windows;
}

// Context menu callbacks by token (the popup menu tokens are the fork's).
std::map<int64_t, CefRefPtr<CefRunContextMenuCallback>>& MenuCallbacks() {
  static std::map<int64_t, CefRefPtr<CefRunContextMenuCallback>> callbacks;
  return callbacks;
}
int64_t g_next_menu_token = 0;

// JS dialog callbacks by token, with the browser that asked and the frames
// that may have asked: CEF does not name the dialog's frame, so these are the
// browser's frames of the dialog's origin when it opened. When every one of
// them has gone (OnFrameDetached) the dialog's frame is gone, and Chromium
// never answers or resets it (an iframe removed while its alert shows).
// Limits: a dialog of an opaque origin (about:blank, srcdoc, data:) matches
// no frame and ends only as before (reset, close); one whose origin another
// live frame shares stays until that frame goes too.
struct PendingDialog {
  int browser_id;
  CefRefPtr<CefJSDialogCallback> callback;
  std::set<std::string> frames;
};
std::map<int64_t, PendingDialog>& DialogCallbacks() {
  static std::map<int64_t, PendingDialog> callbacks;
  return callbacks;
}
int64_t g_next_dialog_token = 0;

// "scheme://host[:port]" of a URL, or "" when it has none (about:, data:).
std::string OriginOf(const std::string& url) {
  const size_t scheme_end = url.find("://");
  if (scheme_end == std::string::npos) {
    return "";
  }
  const size_t path = url.find_first_of("/?#", scheme_end + 3);
  return url.substr(0, path == std::string::npos ? url.size() : path);
}

// The browser's frames whose document is of `origin` now.
std::set<std::string> FramesOfOrigin(CefRefPtr<CefBrowser> browser,
                                     const std::string& origin) {
  std::set<std::string> frames;
  if (origin.empty()) {
    return frames;
  }
  std::vector<CefString> ids;
  browser->GetFrameIdentifiers(ids);
  for (const CefString& id : ids) {
    CefRefPtr<CefFrame> frame = browser->GetFrameByIdentifier(id);
    if (frame && OriginOf(frame->GetURL().ToString()) == origin) {
      frames.insert(id.ToString());
    }
  }
  return frames;
}

void ShowDialog(CefRefPtr<CefBrowser> browser,
                const char* kind,
                const std::string& origin,
                const std::string& message,
                const char* default_text,
                bool is_reload,
                CefRefPtr<CefJSDialogCallback> callback) {
  const int64_t token = ++g_next_dialog_token;
  DialogCallbacks()[token] = {browser->GetIdentifier(), callback,
                              FramesOfOrigin(browser, OriginOf(origin))};
  g_cb.on_dialog(g_cb.context, browser->GetIdentifier(), token, kind,
                 origin.c_str(), message.c_str(), default_text,
                 is_reload ? 1 : 0);
}

CefRefPtr<CefListValue> MenuItems(CefRefPtr<CefMenuModel> model) {
  CefRefPtr<CefListValue> list = CefListValue::Create();
  for (size_t i = 0; i < model->GetCount(); ++i) {
    CefRefPtr<CefDictionaryValue> item = CefDictionaryValue::Create();
    item->SetInt("id", model->GetCommandIdAt(i));
    item->SetString("label", model->GetLabelAt(i));
    item->SetBool("enabled", model->IsEnabledAt(i));
    item->SetBool("checked", model->IsCheckedAt(i));
    CefRefPtr<CefListValue> children = CefListValue::Create();
    switch (model->GetTypeAt(i)) {
      case MENUITEMTYPE_SEPARATOR:
        item->SetString("type", "separator");
        break;
      case MENUITEMTYPE_CHECK:
        item->SetString("type", "check");
        break;
      case MENUITEMTYPE_RADIO:
        item->SetString("type", "radio");
        break;
      case MENUITEMTYPE_SUBMENU:
        item->SetString("type", "submenu");
        if (CefRefPtr<CefMenuModel> sub = model->GetSubMenuAt(i)) {
          children = MenuItems(sub);
        }
        break;
      default:
        item->SetString("type", "command");
        break;
    }
    item->SetList("items", children);
    list->SetDictionary(list->GetSize(), item);
  }
  return list;
}

// The text input state of a tab, for the viewer (rb.text_input).
void OnTextInput(void*,
                 int browser_id,
                 int input_type,
                 const int* rects,
                 int rect_count,
                 const int* caret) {
  if (g_cb.on_text_input) {
    g_cb.on_text_input(g_cb.context, browser_id, input_type, rects, rect_count,
                       caret);
  }
}

// A file: URL: may it load? Anything else is not this check's.
bool FileLoadAllowed(const CefString& url) {
  const std::string text = url.ToString();
  if (text.size() < 5 || strncasecmp(text.c_str(), "file:", 5) != 0) {
    return true;
  }
  return !g_cb.on_file_load || g_cb.on_file_load(g_cb.context, text.c_str());
}

// Refuses file: loads the viewer's policy does not allow, for subresources
// (frames, images, fetch) as well as navigations (IO thread).
class FileLoadGuard : public CefResourceRequestHandler {
 public:
  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser>,
                                   CefRefPtr<CefFrame>,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback>) override {
    return FileLoadAllowed(request->GetURL()) ? RV_CONTINUE : RV_CANCEL;
  }

 private:
  IMPLEMENT_REFCOUNTING(FileLoadGuard);
};

// Answers and forgets every pending dialog of `browser_id` for which `gone`
// holds, telling the host of each (on_dialog_dropped).
template <typename Gone>
void DropDialogs(int browser_id, Gone gone) {
  std::vector<std::pair<int64_t, CefRefPtr<CefJSDialogCallback>>> dropped;
  for (auto it = DialogCallbacks().begin(); it != DialogCallbacks().end();) {
    if (it->second.browser_id == browser_id && gone(it->second)) {
      dropped.emplace_back(it->first, it->second.callback);
      it = DialogCallbacks().erase(it);
    } else {
      ++it;
    }
  }
  // Answered after the map is updated (an answer may re-enter a handler
  // that walks it). The frame is gone, so the answer reaches nothing; it
  // ends CEF's dialog so the page's next one can show.
  for (auto& [token, callback] : dropped) {
    callback->Continue(false, CefString());
    if (g_cb.on_dialog_dropped) {
      g_cb.on_dialog_dropped(g_cb.context, browser_id, token);
    }
  }
}

// --- the page's own background (rb.page `background`) ------------------------
// The browser process reads the page's background facts in the page itself
// over the DevTools protocol (the helper processes run CEF's own subprocess
// binary, so no renderer code of ours runs there): Page.getFrameTree, then
// Page.createIsolatedWorld for the main frame (the page's own scripts never
// see this one's globals, and it never touches the page's), then a long
// Runtime.evaluate of kPageColorScript there. Runtime.enable is never sent.
// The script answers at once when the facts differ from the last ones
// reported, else when the page changes them (its html, head or body
// attributes, a theme-color, the color scheme, a stylesheet or transition
// that ends), and at the latest after 30 s; each answer is evaluated again.
// So the page is read at load and on change, never per frame, and a page
// that scrolls, or whose header or images change, reports nothing new.
// src/page_color.rs turns the facts into the color.

// The long-poll, called with the last facts reported ("" before any).
const char kPageColorScript[] = R"JS(async (LAST) => {
  try {
    const d = document;
    if (d.readyState === 'loading') {
      await new Promise((r) => d.addEventListener('DOMContentLoaded', r, { once: true }));
    }
    // The page's stylesheets first (at most 1.5 s), so a dark page never reports its
    // unstyled white before its own color.
    const sheetsLoading = () => Array.from(d.querySelectorAll('link[rel~="stylesheet" i]')).some(
      (l) => !l.disabled && !l.sheet && (!l.media || matchMedia(l.media).matches));
    if (sheetsLoading()) {
      await new Promise((r) => {
        const end = () => {
          clearTimeout(cap);
          d.removeEventListener('load', settle, true);
          d.removeEventListener('error', settle, true);
          r();
        };
        const settle = () => { if (!sheetsLoading()) end(); };
        const cap = setTimeout(end, 1500);
        d.addEventListener('load', settle, true);
        d.addEventListener('error', settle, true);
      });
    }
    let ctx = null;
    try { ctx = new OffscreenCanvas(1, 1).getContext('2d', { willReadFrequently: true }); } catch (e) {}
    const legacy = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:\s*[,/]\s*([\d.]+)(%?))?\s*\)$/i;
    // Any CSS color as sRGB [r, g, b] (0...255) and alpha (0...1).
    const rgba = (c) => {
      if (!c) return null;
      const m = legacy.exec(c.trim());
      if (m) {
        let a = m[4] === undefined ? 1 : Number(m[4]);
        if (m[5]) a /= 100;
        return [Number(m[1]), Number(m[2]), Number(m[3]), a];
      }
      if (!ctx) return null;
      ctx.clearRect(0, 0, 1, 1);
      ctx.fillStyle = '#0000';
      ctx.fillStyle = c;
      ctx.fillRect(0, 0, 1, 1);
      const p = ctx.getImageData(0, 0, 1, 1).data;
      return [p[0], p[1], p[2], p[3] / 255];
    };
    const theme = () => {
      for (const m of d.querySelectorAll('meta[name="theme-color" i]')) {
        const c = (m.getAttribute('content') || '').trim();
        const media = (m.getAttribute('media') || '').trim();
        if (c && CSS.supports('color', c) && (!media || matchMedia(media).matches)) return rgba(c);
      }
      return null;
    };
    const dark = () => {
      const h = d.documentElement;
      let scheme = h ? (getComputedStyle(h).colorScheme || 'normal') : 'normal';
      if (scheme === 'normal') {
        const m = d.querySelector('meta[name="color-scheme" i]');
        scheme = (m && m.getAttribute('content')) || '';
      }
      const words = scheme.toLowerCase().split(/[\s,]+/);
      return words.includes('dark') &&
        (!words.includes('light') || matchMedia('(prefers-color-scheme: dark)').matches);
    };
    const read = () => {
      const h = d.documentElement;
      const b = d.body;
      const hs = h ? getComputedStyle(h) : null;
      return JSON.stringify({
        html: hs ? rgba(hs.backgroundColor) : null,
        html_image: !!hs && hs.backgroundImage !== 'none',
        body: b ? rgba(getComputedStyle(b).backgroundColor) : null,
        theme: theme(),
        dark: dark(),
      });
    };
    const first = read();
    if (first !== LAST) return first;
    return await new Promise((resolve) => {
      const offs = [];
      let timer = 0;
      let over = false;
      const finish = () => {
        if (over) return;
        over = true;
        clearTimeout(timer);
        for (const off of offs) { try { off(); } catch (e) {} }
        let out = null;
        try { out = read(); } catch (e) {}
        resolve(out);
      };
      // A background mid-transition is not the page's color yet: read it when it ends.
      const moving = () => [d.documentElement, d.body].some((el) => el && el.getAnimations &&
        el.getAnimations().some((a) => a.playState === 'running'));
      const check = () => {
        if (timer || over) return;
        timer = setTimeout(() => {
          timer = 0;
          let changed = true;
          try {
            if (moving()) { check(); return; }
            changed = read() !== LAST;
          } catch (e) {}
          if (changed) finish();
        }, 120);
      };
      const watch = new MutationObserver(check);
      if (d.documentElement) watch.observe(d.documentElement, { attributes: true, childList: true });
      if (d.head) watch.observe(d.head, { attributes: true, childList: true, subtree: true, characterData: true });
      if (d.body) watch.observe(d.body, { attributes: true });
      offs.push(() => watch.disconnect());
      const scheme = matchMedia('(prefers-color-scheme: dark)');
      scheme.addEventListener('change', check);
      offs.push(() => scheme.removeEventListener('change', check));
      for (const type of ['transitionend', 'animationend', 'load']) {
        d.addEventListener(type, check, true);
        offs.push(() => d.removeEventListener(type, check, true));
      }
      const tick = setInterval(check, 2000);
      offs.push(() => clearInterval(tick));
      const cap = setTimeout(finish, 30000);
      offs.push(() => clearTimeout(cap));
    });
  } catch (e) {
    return null;
  }
})JS";

// One browser's reader: a new generation starts at each main-frame load, and
// a reply of an older generation is dropped.
struct PageColorWatch {
  int generation = 0;
  // The isolated world's execution context (0: the main world's, when the
  // world could not be made).
  int context = 0;
  int failures = 0;
  // The facts last reported to the host ("" before the first).
  std::string last;
  CefRefPtr<CefRegistration> registration;
};
std::map<int, PageColorWatch>& PageColorWatches() {
  static std::map<int, PageColorWatch> watches;
  return watches;
}

enum class PageColorStep { kFrameTree, kWorld, kEvaluate };
struct PageColorCall {
  int browser_id;
  int generation;
  PageColorStep step;
};
std::map<int, PageColorCall>& PageColorCalls() {
  static std::map<int, PageColorCall> calls;
  return calls;
}
int g_next_devtools_id = 0;

// A failed step tries the whole chain again after a backoff (250 ms,
// doubling, at most 5 s), at most this many times per generation; the next
// load starts over.
constexpr int kPageColorMaxFailures = 12;

void PageColorChain(int browser_id);

bool PageColorSend(int browser_id,
                   PageColorStep step,
                   const char* method,
                   CefRefPtr<CefDictionaryValue> params) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  auto it = PageColorWatches().find(browser_id);
  if (!browser || it == PageColorWatches().end()) {
    return false;
  }
  if (g_next_devtools_id >= (1 << 30)) {
    g_next_devtools_id = 0;
  }
  const int id = ++g_next_devtools_id;
  PageColorCalls()[id] = {browser_id, it->second.generation, step};
  if (browser->GetHost()->ExecuteDevToolsMethod(id, method, params) == 0) {
    PageColorCalls().erase(id);
    return false;
  }
  return true;
}

void PageColorFailed(int browser_id, int generation) {
  auto it = PageColorWatches().find(browser_id);
  if (it == PageColorWatches().end() || it->second.generation != generation) {
    return;
  }
  PageColorWatch& watch = it->second;
  if (++watch.failures > kPageColorMaxFailures) {
    return;
  }
  const int64_t delay =
      std::min<int64_t>(5000, int64_t{250} << std::min(watch.failures - 1, 5));
  CefPostDelayedTask(
      TID_UI,
      base::BindOnce(
          [](int id, int gen) {
            auto watch = PageColorWatches().find(id);
            if (watch == PageColorWatches().end() ||
                watch->second.generation != gen) {
              return;
            }
            watch->second.context = 0;
            PageColorChain(id);
          },
          browser_id, generation),
      delay);
}

void PageColorEvaluate(int browser_id) {
  auto it = PageColorWatches().find(browser_id);
  if (it == PageColorWatches().end()) {
    return;
  }
  CefRefPtr<CefValue> last = CefValue::Create();
  last->SetString(it->second.last);
  const std::string literal = CefWriteJSON(last, JSON_WRITER_DEFAULT).ToString();
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("expression", std::string("(") + kPageColorScript + ")(" +
                                      literal + ")");
  params->SetBool("awaitPromise", true);
  params->SetBool("returnByValue", true);
  params->SetBool("silent", true);
  if (it->second.context > 0) {
    params->SetInt("contextId", it->second.context);
  }
  if (!PageColorSend(browser_id, PageColorStep::kEvaluate, "Runtime.evaluate",
                     params)) {
    PageColorFailed(browser_id, it->second.generation);
  }
}

// Starts the chain in the current generation.
void PageColorChain(int browser_id) {
  auto it = PageColorWatches().find(browser_id);
  if (it == PageColorWatches().end()) {
    return;
  }
  if (!PageColorSend(browser_id, PageColorStep::kFrameTree, "Page.getFrameTree",
                     CefDictionaryValue::Create())) {
    PageColorFailed(browser_id, it->second.generation);
  }
}

// A new document in the main frame: a new generation reads it.
void PageColorBegin(int browser_id) {
  auto it = PageColorWatches().find(browser_id);
  if (it == PageColorWatches().end()) {
    return;
  }
  ++it->second.generation;
  it->second.failures = 0;
  it->second.context = 0;
  PageColorChain(browser_id);
}

void PageColorForget(int browser_id) {
  PageColorWatches().erase(browser_id);
  for (auto it = PageColorCalls().begin(); it != PageColorCalls().end();) {
    if (it->second.browser_id == browser_id) {
      it = PageColorCalls().erase(it);
    } else {
      ++it;
    }
  }
}

// A DevTools reply: the next step of its browser's chain.
void PageColorResult(int message_id,
                     bool success,
                     const void* result,
                     size_t result_size) {
  auto call_it = PageColorCalls().find(message_id);
  if (call_it == PageColorCalls().end()) {
    return;
  }
  const PageColorCall call = call_it->second;
  PageColorCalls().erase(call_it);
  auto it = PageColorWatches().find(call.browser_id);
  if (it == PageColorWatches().end() ||
      it->second.generation != call.generation) {
    return;
  }
  CefRefPtr<CefValue> value =
      success && result && result_size > 0
          ? CefParseJSON(result, result_size, JSON_PARSER_RFC)
          : nullptr;
  CefRefPtr<CefDictionaryValue> dict =
      value && value->GetType() == VTYPE_DICTIONARY ? value->GetDictionary()
                                                    : nullptr;
  switch (call.step) {
    case PageColorStep::kFrameTree: {
      CefRefPtr<CefDictionaryValue> tree =
          dict ? dict->GetDictionary("frameTree") : nullptr;
      CefRefPtr<CefDictionaryValue> frame =
          tree ? tree->GetDictionary("frame") : nullptr;
      const std::string frame_id =
          frame ? frame->GetString("id").ToString() : std::string();
      if (frame_id.empty()) {
        PageColorEvaluate(call.browser_id);
        return;
      }
      CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
      params->SetString("frameId", frame_id);
      params->SetString("worldName", "cmux-page-color");
      params->SetBool("grantUniveralAccess", false);
      if (!PageColorSend(call.browser_id, PageColorStep::kWorld,
                         "Page.createIsolatedWorld", params)) {
        PageColorEvaluate(call.browser_id);
      }
      return;
    }
    case PageColorStep::kWorld:
      // No world: the main world's context (Runtime.evaluate's default).
      it->second.context = dict && dict->GetType("executionContextId") == VTYPE_INT
                               ? dict->GetInt("executionContextId")
                               : 0;
      PageColorEvaluate(call.browser_id);
      return;
    case PageColorStep::kEvaluate: {
      CefRefPtr<CefDictionaryValue> out =
          dict && !dict->HasKey("exceptionDetails") ? dict->GetDictionary("result")
                                                    : nullptr;
      if (!out || out->GetType("value") != VTYPE_STRING) {
        // A navigation destroyed the world, or the script failed.
        PageColorFailed(call.browser_id, call.generation);
        return;
      }
      const std::string facts = out->GetString("value").ToString();
      it->second.failures = 0;
      if (facts != it->second.last) {
        it->second.last = facts;
        if (g_cb.on_page_colors) {
          g_cb.on_page_colors(g_cb.context, call.browser_id, facts.c_str());
        }
      }
      PageColorEvaluate(call.browser_id);
      return;
    }
  }
}

class Client : public CefClient,
               public CefContextMenuHandler,
               public CefDevToolsMessageObserver,
               public CefDisplayHandler,
               public CefFindHandler,
               public CefFrameHandler,
               public CefJSDialogHandler,
               public CefKeyboardHandler,
               public CefLifeSpanHandler,
               public CefLoadHandler,
               public CefRequestHandler {
 public:
  explicit Client(int request)
      : request_(request), file_guard_(new FileLoadGuard) {}

  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  // A navigation (top level or a frame) to a file: URL the policy refuses
  // never starts (UI thread).
  bool OnBeforeBrowse(CefRefPtr<CefBrowser>,
                      CefRefPtr<CefFrame>,
                      CefRefPtr<CefRequest> request,
                      bool,
                      bool) override {
    return !FileLoadAllowed(request->GetURL());
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser>,
      CefRefPtr<CefFrame>,
      CefRefPtr<CefRequest>,
      bool,
      bool,
      const CefString&,
      bool&) override {
    return file_guard_;
  }

  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
    return this;
  }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefFrameHandler> GetFrameHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  bool RunContextMenu(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame>,
                      CefRefPtr<CefContextMenuParams> params,
                      CefRefPtr<CefMenuModel> model,
                      CefRefPtr<CefRunContextMenuCallback> callback) override {
    if (!g_cb.on_context_menu) {
      return false;
    }
    const int64_t token = ++g_next_menu_token;
    MenuCallbacks()[token] = callback;
    CefRefPtr<CefValue> items = CefValue::Create();
    items->SetList(MenuItems(model));
    const std::string json =
        CefWriteJSON(items, JSON_WRITER_DEFAULT).ToString();
    g_cb.on_context_menu(g_cb.context, browser->GetIdentifier(), token,
                         params->GetXCoord(), params->GetYCoord(),
                         json.c_str());
    return true;
  }

  // JS dialogs show as native sheets on the viewer (rb.dialog.show); the
  // callback waits for rb_shim_dialog_result.
  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString& origin_url,
                  JSDialogType dialog_type,
                  const CefString& message_text,
                  const CefString& default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override {
    if (!g_cb.on_dialog) {
      return false;
    }
    suppress_message = false;
    const char* kind = dialog_type == JSDIALOGTYPE_CONFIRM  ? "confirm"
                       : dialog_type == JSDIALOGTYPE_PROMPT ? "prompt"
                                                            : "alert";
    const std::string default_text = default_prompt_text.ToString();
    ShowDialog(browser, kind, origin_url.ToString(), message_text.ToString(),
               dialog_type == JSDIALOGTYPE_PROMPT ? default_text.c_str()
                                                  : nullptr,
               false, callback);
    return true;
  }

  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    if (!g_cb.on_dialog) {
      return false;
    }
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    const std::string origin = main ? main->GetURL().ToString() : "";
    ShowDialog(browser, "beforeunload", origin, message_text.ToString(),
               nullptr, is_reload, callback);
    return true;
  }

  // Navigation (or close) drops the page's dialogs: forget their callbacks
  // and let the host cancel them on the viewers (rb.dialog.cancel).
  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override {
    const int id = browser->GetIdentifier();
    bool dropped = false;
    for (auto it = DialogCallbacks().begin(); it != DialogCallbacks().end();) {
      if (it->second.browser_id == id) {
        it = DialogCallbacks().erase(it);
        dropped = true;
      } else {
        ++it;
      }
    }
    if (dropped && g_cb.on_dialog_reset) {
      g_cb.on_dialog_reset(g_cb.context, id);
    }
  }

  // A frame went away (an iframe removed, or replaced by a navigation in
  // another process): a dialog whose possible frames are all gone was its,
  // and Chromium drops it without an answer or a reset.
  void OnFrameDetached(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame) override {
    const std::string id = frame->GetIdentifier().ToString();
    DropDialogs(browser->GetIdentifier(), [&id](PendingDialog& pending) {
      if (pending.frames.erase(id) == 0) {
        return false;
      }
      return pending.frames.empty();
    });
  }

  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int,
                    int count,
                    const CefRect&,
                    int active_match_ordinal,
                    bool final_update) override {
    if (g_cb.on_find_result) {
      g_cb.on_find_result(g_cb.context, browser->GetIdentifier(), count,
                          active_match_ordinal, final_update ? 1 : 0);
    }
  }

  // Chromium opens a link in a new tab or window through here (Cmd-click,
  // the context menu's Open Link in New Tab or Window, Search the web for):
  // it opens in the App as a remote tab of its own (rb.open_tab), never as a
  // tab of the hidden window no viewer sees. A current-tab navigation, a
  // download and an ignored open proceed as Chromium decides.
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame>,
                        const CefString& target_url,
                        WindowOpenDisposition target_disposition,
                        bool user_gesture) override {
    switch (target_disposition) {
      case CEF_WOD_UNKNOWN:
      case CEF_WOD_CURRENT_TAB:
      case CEF_WOD_SAVE_TO_DISK:
      case CEF_WOD_IGNORE_ACTION:
        return false;
      default:
        break;
    }
    // An open without a user gesture goes Chromium's way, popup blocker
    // included, as before: only what the person asked for becomes a tab.
    if (!g_cb.on_open_tab || !user_gesture) {
      return false;
    }
    const std::string url = target_url.ToString();
    g_cb.on_open_tab(g_cb.context, browser->GetIdentifier(), url.c_str(),
                     static_cast<int>(target_disposition), 1);
    return true;
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser,
                     const CefString& title) override {
    if (g_cb.on_title) {
      g_cb.on_title(g_cb.context, browser->GetIdentifier(),
                    title.ToString().c_str());
    }
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (frame->IsMain() && g_cb.on_url) {
      g_cb.on_url(g_cb.context, browser->GetIdentifier(),
                  url.ToString().c_str());
    }
  }

  // A new document in the main frame: its background is read again (the
  // last one stays in rb.page until it reports).
  void OnLoadStart(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   cef_transition_type_t) override {
    if (frame && frame->IsMain()) {
      PageColorBegin(browser->GetIdentifier());
    }
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>,
                              int message_id,
                              bool success,
                              const void* result,
                              size_t result_size) override {
    PageColorResult(message_id, success, result, result_size);
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
    if (g_cb.on_loading_state) {
      g_cb.on_loading_state(g_cb.context, browser->GetIdentifier(),
                            isLoading ? 1 : 0, canGoBack ? 1 : 0,
                            canGoForward ? 1 : 0);
    }
  }

  // The viewer draws the cursor (rb.cursor); the headless window sets none.
  bool OnCursorChange(CefRefPtr<CefBrowser> browser,
                      CefCursorHandle,
                      cef_cursor_type_t type,
                      const CefCursorInfo&) override {
    if (!g_cb.on_cursor) {
      return false;
    }
    g_cb.on_cursor(g_cb.context, browser->GetIdentifier(),
                   static_cast<int>(type));
    return true;
  }

  // A new tab or window opens in the App as a remote tab of its own
  // (rb.open_tab): the native popup is cancelled.
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame>,
                     int,
                     const CefString& target_url,
                     const CefString&,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures&,
                     CefWindowInfo&,
                     CefRefPtr<CefClient>&,
                     CefBrowserSettings&,
                     CefRefPtr<CefDictionaryValue>&,
                     bool*) override {
    if (!g_cb.on_open_tab) {
      return false;
    }
    const std::string url = target_url.ToString();
    g_cb.on_open_tab(g_cb.context, browser->GetIdentifier(), url.c_str(),
                     static_cast<int>(target_disposition),
                     user_gesture ? 1 : 0);
    return true;
  }

  bool OnKeyEvent(CefRefPtr<CefBrowser> browser,
                  const CefKeyEvent& event,
                  CefEventHandle) override {
    // In remote presentation (RP4) only keys the page did not handle get
    // here; the viewer runs its own action for them.
    if (event.type == KEYEVENT_RAWKEYDOWN && g_cb.on_key_unhandled) {
      g_cb.on_key_unhandled(g_cb.context, browser->GetIdentifier(), "",
                            static_cast<int>(event.modifiers));
    }
    return false;
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    Browsers()[browser->GetIdentifier()] = browser;
    // The tab's top-level window, so a screen change can resize it.
    if (auto view = CefBrowserView::GetForBrowser(browser)) {
      if (auto window = view->GetWindow()) {
        Windows()[browser->GetIdentifier()] = window;
      }
    }
    if (g_rp.text_input_watch) {
      g_rp.text_input_watch(browser->GetIdentifier(), &OnTextInput, nullptr);
    }
    // The reader starts at the first main-frame load (OnLoadStart): the
    // browser's initial empty document would report a white that no page has.
    if (g_cb.on_page_colors) {
      PageColorWatches()[browser->GetIdentifier()].registration =
          browser->GetHost()->AddDevToolsMessageObserver(this);
    }
    if (g_cb.on_tab_created) {
      g_cb.on_tab_created(g_cb.context, request_, browser->GetIdentifier());
    }
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    const int id = browser->GetIdentifier();
    // The tab's dialogs close with it, unanswered.
    DropDialogs(id, [](PendingDialog&) { return true; });
    PageColorForget(id);
    Browsers().erase(id);
    Windows().erase(id);
    if (g_cb.on_tab_closed) {
      g_cb.on_tab_closed(g_cb.context, id);
    }
    if (g_quitting && Browsers().empty()) {
      CefQuitMessageLoop();
    }
  }

 private:
  const int request_;
  CefRefPtr<FileLoadGuard> file_guard_;
  IMPLEMENT_REFCOUNTING(Client);
};

class BrowserViewDelegate : public CefBrowserViewDelegate {
 public:
  cef_runtime_style_t GetBrowserRuntimeStyle() override {
    return CEF_RUNTIME_STYLE_CHROME;
  }

 private:
  IMPLEMENT_REFCOUNTING(BrowserViewDelegate);
};

class WindowDelegate : public CefWindowDelegate {
 public:
  WindowDelegate(CefRefPtr<CefBrowserView> view, int width, int height)
      : view_(view), width_(width), height_(height) {}
  void OnWindowCreated(CefRefPtr<CefWindow> window) override {
    window->AddChildView(view_);
    window->Show();  // headless with --cmux-remote-presentation (RP1)
  }
  void OnWindowDestroyed(CefRefPtr<CefWindow>) override { view_ = nullptr; }
  CefRect GetInitialBounds(CefRefPtr<CefWindow>) override {
    return CefRect(0, 0, width_, height_);
  }
  bool IsFrameless(CefRefPtr<CefWindow>) override { return true; }
  bool CanClose(CefRefPtr<CefWindow>) override {
    CefRefPtr<CefBrowser> browser = view_ ? view_->GetBrowser() : nullptr;
    return browser ? browser->GetHost()->TryCloseBrowser() : true;
  }
  cef_runtime_style_t GetWindowRuntimeStyle() override {
    return CEF_RUNTIME_STYLE_CHROME;
  }

 private:
  CefRefPtr<CefBrowserView> view_;
  const int width_;
  const int height_;
  IMPLEMENT_REFCOUNTING(WindowDelegate);
};

void OnFrame(void*, int browser_id, const rb_frame_t* frame) {
  if (g_cb.on_frame) {
    g_cb.on_frame(g_cb.context, browser_id, frame);
  } else {
    g_rp.frame_release(frame->lease);
  }
}

void OnNeedsBeginFrames(void*, int browser_id, int needs) {
  if (g_cb.on_needs_begin_frames) {
    g_cb.on_needs_begin_frames(g_cb.context, browser_id, needs);
  }
}

void OnPopupMenu(void*, int browser_id, int64_t token, int x, int y, int w,
                 int h, const char* items, int selected, int multiple, int,
                 double) {
  if (g_cb.on_popup_menu) {
    g_cb.on_popup_menu(g_cb.context, browser_id, token, x, y, w, h, items,
                       selected, multiple);
  }
}

void OnSurface(void*, int browser_id, int surface_id, int kind, int visible,
               int x, int y, int w, int h) {
  if (g_cb.on_surface) {
    g_cb.on_surface(g_cb.context, browser_id, surface_id, kind, visible, x, y,
                    w, h);
  }
}

// The fork's frame callback gives the surface id in place of the browser id.
void OnSurfaceFrame(void*, int surface_id, const rb_frame_t* frame) {
  if (g_cb.on_surface_frame) {
    g_cb.on_surface_frame(g_cb.context, surface_id, frame);
  } else {
    g_rp.frame_release(frame->lease);
  }
}

class App : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }
  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) {
      return;
    }
    std::vector<std::string> switches = {"cmux-remote-presentation"};
    if (g_external_begin_frames) {
      switches.push_back("cmux-remote-begin-frames");
    }
    // No login Keychain. Without this the network service waits for the
    // "Chromium Safe Storage" key before it reads cookies, so every http(s)
    // request hangs before its transaction starts and the tab never paints
    // (data: and about:blank still render). The key's ACL names whichever
    // app made it, so this background host, which can show no prompt, never
    // gets it. Its profile is fresh per launch and removed on exit, so there
    // is nothing at rest worth the Keychain.
    switches.push_back("use-mock-keychain");
    switches.push_back("no-first-run");
    switches.push_back("disable-field-trial-config");
    // Through the app's filter, as the app's own hosts do (shim_client.mm,
    // browser_host_main.mm): a --no-sandbox or --single-process the host was
    // started with is dropped here, before Chromium reads it.
    for (const std::string& name : cmux_shim::ApplySwitches(command_line, switches)) {
      NSLog(@"cmux remote browser host: Chromium switch refused (weakens the sandbox): %s",
            name.c_str());
    }
  }
  void OnContextInitialized() override {
    if (g_rp.set_needs_begin_frames_handler) {
      g_rp.set_needs_begin_frames_handler(&OnNeedsBeginFrames, nullptr);
    }
    if (g_rp.set_popup_menu_handler) {
      g_rp.set_popup_menu_handler(&OnPopupMenu, nullptr);
    }
    if (g_rp.set_surface_handler) {
      g_rp.set_surface_handler(&OnSurface, nullptr);
    }
    if (g_cb.on_ready) {
      g_cb.on_ready(g_cb.context);
    }
  }

 private:
  IMPLEMENT_REFCOUNTING(App);
};

}  // namespace

extern "C" {

int rb_shim_run(int argc,
                char** argv,
                const char* cache_dir,
                int external_begin_frames,
                const rb_shim_callbacks_t* callbacks) {
  bool helper = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strncmp(argv[i], "--type=", 7) == 0) {
      helper = true;
    }
  }
  if (helper) {
    // A Chromium subprocess when the helper apps hold copies of this binary
    // (remote-browser-host-layout.sh; the small helper is
    // rb_host_helper_main.mm). It enters Chromium's sandbox before the
    // framework loads, as the app's helpers do (helper_main.mm): the
    // renderer, GPU and utility processes run under their Seatbelt profiles.
    CefScopedSandboxContext sandbox_context;
    if (!sandbox_context.Initialize(argc, argv)) {
      return 1;
    }
    CefScopedLibraryLoader helper_loader;
    if (!helper_loader.LoadInHelper()) {
      return 1;
    }
    CefMainArgs helper_args(argc, argv);
    return CefExecuteProcess(helper_args, nullptr, nullptr);
  }
  CefScopedLibraryLoader loader;
  if (!loader.LoadInMain()) {
    return 1;
  }
  // Do not forward the host process's raw argv into Chromium (matches
  // shim_process.mm and browser_host_main.mm); OnBeforeCommandLineProcessing
  // supplies every Chromium switch through cmux_shim::ApplySwitches.
  CefMainArgs main_args(0, nullptr);
  if (!callbacks || !cache_dir) {
    return 2;
  }
  g_cb = *callbacks;
  g_external_begin_frames = external_begin_frames != 0;
  @autoreleasepool {
    [RbShimApplication sharedApplication];
    // A background app: no Dock icon, no menu bar (the server's console
    // belongs to whoever sits there).
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSString* bundle_path = [[NSBundle mainBundle] bundlePath];
    NSString* private_frameworks = [[NSBundle mainBundle] privateFrameworksPath];
    if (!bundle_path || !private_frameworks) {
      return 3;
    }
    const std::string main_bundle_real = CanonicalPath(bundle_path);
    NSString* framework_bundle = [private_frameworks
        stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    const std::string framework_bundle_real = CanonicalPath(framework_bundle);
    if (main_bundle_real.empty() || framework_bundle_real.empty()) {
      return 3;
    }
    const std::string framework_binary =
        framework_bundle_real + "/Chromium Embedded Framework";
    if (!BindRp(framework_binary)) {
      return 3;  // Not a remote presentation framework (API < 19).
    }
    CefSettings settings;
    // Chromium's sandbox stays on, as in Chrome and the app's own hosts
    // (shim_process.mm, browser_host_main.mm): each helper enters it before
    // CEF loads. tests/test_cef_sandbox_guard.py fails a host that turns it
    // off; tests/sandbox_cef.rs checks the running helpers.
    settings.no_sandbox = false;
    CefString(&settings.root_cache_path) = cache_dir;
    CefString(&settings.cache_path) = std::string(cache_dir) + "/profile";
    settings.log_severity = LOGSEVERITY_WARNING;
    // CEF defaults the main bundle to the top-level .app in the executable's
    // path. A DEV cmux-next app embeds the host at
    // Contents/Helpers/cmux-remote-browser-host.app, so without this CEF looks
    // for the host's helper apps in the outer app and every child process
    // fails to launch. Pass canonical paths for both the main bundle and the
    // framework bundle so CEF's macOS Seatbelt FRAMEWORK_PATH rule (API 44)
    // grants child processes read-only access when the framework is symlinked
    // into the outer app (including under /private/tmp).
    CefString(&settings.main_bundle_path) = main_bundle_real;
    CefString(&settings.framework_dir_path) = framework_bundle_real;
    CefRefPtr<App> app(new App());
    if (!CefInitialize(main_args, settings, app, nullptr)) {
      return 4;
    }
    CefRunMessageLoop();
    // Menus and dialogs still open when the host quits (the viewer left with
    // one showing) hold CEF callbacks: answer and drop them before
    // CefShutdown, or their static maps release them during exit, after
    // shutdown, which is a CEF fatal check.
    for (auto& entry : MenuCallbacks()) {
      entry.second->Cancel();
    }
    MenuCallbacks().clear();
    for (auto& entry : DialogCallbacks()) {
      entry.second.callback->Continue(false, CefString());
    }
    DialogCallbacks().clear();
    Browsers().clear();
    Windows().clear();
    CefShutdown();
  }
  return 0;
}

void rb_shim_quit(void) {
  g_quitting = true;
  if (Browsers().empty()) {
    CefQuitMessageLoop();
    return;
  }
  // Copy: closing erases from the map in OnBeforeClose.
  std::vector<CefRefPtr<CefBrowser>> open;
  for (const auto& [id, browser] : Browsers()) {
    open.push_back(browser);
  }
  for (const auto& browser : open) {
    if (g_rp.capture_stop) {
      g_rp.capture_stop(browser->GetIdentifier());
    }
    browser->GetHost()->CloseBrowser(true);
  }
}

void rb_shim_post(void (*fn)(void*), void* ctx) {
  CefPostTask(TID_UI, base::BindOnce([](void (*fn)(void*), void* ctx) { fn(ctx); },
                                     fn, ctx));
}

void rb_shim_post_delayed(void (*fn)(void*), void* ctx, int64_t delay_ms) {
  CefPostDelayedTask(
      TID_UI,
      base::BindOnce([](void (*fn)(void*), void* ctx) { fn(ctx); }, fn, ctx),
      delay_ms);
}

int rb_shim_set_screen(int width_dip, int height_dip, double scale) {
  if (!g_rp.set_screen || !g_rp.set_screen(width_dip, height_dip, scale)) {
    return 0;
  }
  // The virtual screen alone leaves the page at its window's first size:
  // the viewport is the window's, so every tab window takes the new size.
  if (width_dip > 0 && height_dip > 0) {
    for (auto& entry : Windows()) {
      entry.second->SetSize(CefSize(width_dip, height_dip));
    }
  }
  return 1;
}

int rb_shim_open_tab(int request,
                     const char* url,
                     int width_dip,
                     int height_dip) {
  if (!url || width_dip <= 0 || height_dip <= 0) {
    return 0;
  }
  CefBrowserSettings settings;
  settings.background_color = 0xFFFFFFFF;
  auto view = CefBrowserView::CreateBrowserView(
      new Client(request), url, settings, nullptr, nullptr,
      new BrowserViewDelegate());
  CefRefPtr<CefWindow> window = CefWindow::CreateTopLevelWindow(
      new WindowDelegate(view, width_dip, height_dip));
  return window ? 1 : 0;
}

int rb_shim_set_tab_screen(int browser_id,
                           int width_dip,
                           int height_dip,
                           double scale) {
  if (!g_rp.set_screen || !g_rp.set_screen(width_dip, height_dip, scale)) {
    return 0;
  }
  // A shared host's tabs each have their own viewer: only this tab's window
  // takes the new size.
  auto window = Windows().find(browser_id);
  if (width_dip > 0 && height_dip > 0 && window != Windows().end()) {
    window->second->SetSize(CefSize(width_dip, height_dip));
  }
  return 1;
}

// Opens a shared host's tab once its own request context (its profile) is
// initialized.
class TabContextOpener : public CefRequestContextHandler {
 public:
  TabContextOpener(int request, std::string url, int width, int height)
      : request_(request), url_(std::move(url)), width_(width), height_(height) {}
  void OnRequestContextInitialized(
      CefRefPtr<CefRequestContext> context) override {
    if (g_quitting) {
      return;
    }
    CefBrowserSettings settings;
    settings.background_color = 0xFFFFFFFF;
    auto view = CefBrowserView::CreateBrowserView(
        new Client(request_), url_, settings, nullptr, context,
        new BrowserViewDelegate());
    if (!view) {
      return;
    }
    CefWindow::CreateTopLevelWindow(new WindowDelegate(view, width_, height_));
  }

 private:
  const int request_;
  const std::string url_;
  const int width_;
  const int height_;
  IMPLEMENT_REFCOUNTING(TabContextOpener);
};

int rb_shim_open_tab_in(int request,
                        const char* url,
                        int width_dip,
                        int height_dip,
                        const char* cache_dir) {
  if (!url || !cache_dir || width_dip <= 0 || height_dip <= 0) {
    return 0;
  }
  // The tab's own request context: a cache path of its own (directly under
  // the root cache path) is a profile of its own, so cookies, storage and the
  // HTTP cache are this tab's alone, as when each tab had a host. Chrome
  // creates an on-disk profile asynchronously: a browser view asked for
  // before then is null, so the tab opens when its context is initialized.
  CefRequestContextSettings context_settings;
  CefString(&context_settings.cache_path) = cache_dir;
  CefRefPtr<CefRequestContext> context = CefRequestContext::CreateContext(
      context_settings, new TabContextOpener(request, url, width_dip, height_dip));
  return context ? 1 : 0;
}

void rb_shim_close_tab(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserFor(browser_id)) {
    if (g_rp.capture_stop) {
      g_rp.capture_stop(browser_id);
    }
    browser->GetHost()->CloseBrowser(true);
  }
}

int rb_shim_capture(int browser_id, int on, int min_period_us) {
  if (on) {
    return g_rp.capture_start(browser_id, min_period_us, /*prefer_gpu=*/1,
                              &OnFrame, nullptr);
  }
  return g_rp.capture_stop ? g_rp.capture_stop(browser_id) : 0;
}

int rb_shim_capture_refresh(int browser_id) {
  return g_rp.capture_refresh ? g_rp.capture_refresh(browser_id) : 0;
}

void rb_shim_frame_release(int64_t lease) {
  g_rp.frame_release(lease);
}

int rb_shim_begin_frame(int browser_id, int64_t interval_us) {
  return g_rp.begin_frame
             ? g_rp.begin_frame(browser_id, interval_us, nullptr, nullptr)
             : 0;
}

int rb_shim_send_key(int browser_id,
                     int down,
                     const char* code,
                     const char* key,
                     const char* text,
                     const char* unmodified_text,
                     int modifiers,
                     const char* const* command_names,
                     const char* const* command_values,
                     int command_count) {
  return g_rp.send_key(browser_id, down, code, key, text, unmodified_text,
                       modifiers, command_names, command_values,
                       command_count);
}

int rb_shim_send_mouse(int browser_id,
                       int kind,
                       double x,
                       double y,
                       int button,
                       int click_count,
                       int modifiers) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  CefMouseEvent event;
  event.x = static_cast<int>(x);
  event.y = static_cast<int>(y);
  // CMUX_RP_MOD_* to CEF flags.
  uint32_t flags = 0;
  if (modifiers & 1) flags |= EVENTFLAG_SHIFT_DOWN;
  if (modifiers & 2) flags |= EVENTFLAG_CONTROL_DOWN;
  if (modifiers & 4) flags |= EVENTFLAG_ALT_DOWN;
  if (modifiers & 8) flags |= EVENTFLAG_COMMAND_DOWN;
  event.modifiers = flags;
  auto host = browser->GetHost();
  const cef_mouse_button_type_t type =
      button == 2 ? MBT_RIGHT : button == 1 ? MBT_MIDDLE : MBT_LEFT;
  switch (kind) {
    case 0:
      host->SendMouseMoveEvent(event, false);
      return 1;
    case 1:
      host->SendMouseClickEvent(event, type, false, click_count);
      return 1;
    case 2:
      host->SendMouseClickEvent(event, type, true, click_count);
      return 1;
    default:
      return 0;
  }
}

int rb_shim_send_wheel(int browser_id,
                       double x,
                       double y,
                       double dx,
                       double dy,
                       int precise,
                       int phase,
                       int momentum_phase,
                       int modifiers) {
  return g_rp.send_wheel ? g_rp.send_wheel(browser_id, x, y, dx, dy, precise,
                                           phase, momentum_phase, modifiers)
                         : 0;
}

int rb_shim_send_pinch(int browser_id,
                       int phase,
                       double scale,
                       double x,
                       double y) {
  return g_rp.send_pinch ? g_rp.send_pinch(browser_id, phase, scale, x, y)
                         : 0;
}

int rb_shim_ime_set_composition(int browser_id,
                                const char* text_utf8,
                                int selection_start,
                                int selection_end,
                                int replace_start,
                                int replace_end) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser || !text_utf8) {
    return 0;
  }
  const CefString text(text_utf8);
  CefCompositionUnderline line;
  line.range = CefRange(0, static_cast<uint32_t>(text.length()));
  line.color = 0xFF000000;
  line.background_color = 0;
  line.thick = 0;
  line.style = CEF_CUS_SOLID;
  const CefRange replace = replace_start < 0
                               ? CefRange::InvalidRange()
                               : CefRange(replace_start, replace_end);
  browser->GetHost()->ImeSetComposition(
      text, {line}, replace, CefRange(selection_start, selection_end));
  return 1;
}

int rb_shim_ime_commit(int browser_id,
                       const char* text_utf8,
                       int replace_start,
                       int replace_end) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser || !text_utf8) {
    return 0;
  }
  const CefRange replace = replace_start < 0
                               ? CefRange::InvalidRange()
                               : CefRange(replace_start, replace_end);
  browser->GetHost()->ImeCommitText(text_utf8, replace, 0);
  return 1;
}

int rb_shim_ime_finish(int browser_id, int keep_selection) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->GetHost()->ImeFinishComposingText(keep_selection != 0);
  return 1;
}

int rb_shim_ime_cancel(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->GetHost()->ImeCancelComposition();
  return 1;
}

int rb_shim_dialog_result(int64_t token, int accept, const char* text_utf8) {
  auto it = DialogCallbacks().find(token);
  if (it == DialogCallbacks().end()) {
    return 0;
  }
  CefRefPtr<CefJSDialogCallback> callback = it->second.callback;
  DialogCallbacks().erase(it);
  callback->Continue(accept != 0, CefString(text_utf8 ? text_utf8 : ""));
  return 1;
}

int rb_shim_context_menu_result(int64_t token, int command_id) {
  auto it = MenuCallbacks().find(token);
  if (it == MenuCallbacks().end()) {
    return 0;
  }
  CefRefPtr<CefRunContextMenuCallback> callback = it->second;
  MenuCallbacks().erase(it);
  if (command_id < 0) {
    callback->Cancel();
  } else {
    callback->Continue(command_id, EVENTFLAG_NONE);
  }
  return 1;
}

int rb_shim_load_url(int browser_id, const char* url_utf8) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  CefRefPtr<CefFrame> main = browser ? browser->GetMainFrame() : nullptr;
  if (!main || !url_utf8) {
    return 0;
  }
  main->LoadURL(url_utf8);
  return 1;
}

int rb_shim_go_back(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->GoBack();
  return 1;
}

int rb_shim_go_forward(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->GoForward();
  return 1;
}

int rb_shim_reload(int browser_id, int ignore_cache) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  if (ignore_cache) {
    browser->ReloadIgnoreCache();
  } else {
    browser->Reload();
  }
  return 1;
}

int rb_shim_stop_load(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->StopLoad();
  return 1;
}

int rb_shim_find(int browser_id,
                 const char* text_utf8,
                 int forward,
                 int match_case,
                 int find_next) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  // Chromium refuses an empty search (the host sends a stop instead).
  if (!browser || !text_utf8 || text_utf8[0] == '\0') {
    return 0;
  }
  browser->GetHost()->Find(CefString(text_utf8), forward != 0,
                           match_case != 0, find_next != 0);
  return 1;
}

int rb_shim_stop_finding(int browser_id, int keep_selection) {
  CefRefPtr<CefBrowser> browser = BrowserFor(browser_id);
  if (!browser) {
    return 0;
  }
  browser->GetHost()->StopFinding(keep_selection == 0);
  return 1;
}

int rb_shim_set_active(int browser_id, int active) {
  return g_rp.set_active ? g_rp.set_active(browser_id, active) : 0;
}

int rb_shim_surface_capture(int surface_id) {
  return g_rp.surface_capture_start
             ? g_rp.surface_capture_start(surface_id, /*min_period_us=*/0,
                                          /*prefer_gpu=*/1, &OnSurfaceFrame,
                                          nullptr)
             : 0;
}

int rb_shim_surface_send_mouse(int surface_id,
                               int kind,
                               double x,
                               double y,
                               int button,
                               int click_count,
                               int modifiers) {
  return g_rp.surface_send_mouse
             ? g_rp.surface_send_mouse(surface_id, kind, x, y, button,
                                       click_count, modifiers)
             : 0;
}

int rb_shim_surface_close(int surface_id) {
  return g_rp.surface_close ? g_rp.surface_close(surface_id) : 0;
}

int rb_shim_surface_refresh(int surface_id) {
  return g_rp.surface_refresh ? g_rp.surface_refresh(surface_id) : 0;
}

int rb_shim_popup_menu_result(int64_t token, const int* indices, int count) {
  return g_rp.popup_menu_result ? g_rp.popup_menu_result(token, indices, count)
                                : 0;
}

}  // extern "C"
