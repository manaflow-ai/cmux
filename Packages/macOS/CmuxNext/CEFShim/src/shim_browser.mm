// Per-browser commands: window creation, fork tab API, navigation, find,
// zoom, DevTools methods, extension actions.

#import <AppKit/AppKit.h>

#include <cstring>
#include <string>

#include "devtools_message_id.h"
#include "page_call.h"
#include "include/cef_parser.h"
#include "include/cef_task.h"
#include "include/cef_values.h"
#include "shim_internal.h"

using namespace cmux_shim;

namespace {

CefRefPtr<CefBrowserHost> HostOf(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  return browser ? browser->GetHost() : nullptr;
}

// Asks each page view (WebContentsViewCocoa) at or under `view` to read its
// visibility again: Chromium's own -updateWebContentsVisibility, which it runs
// in -viewDidMoveToWindow, -viewDidHide, -viewDidUnhide and
// -windowChangedOcclusionState: (content/app_shim_remote_cocoa/web_contents_view_cocoa.mm).
// A page view's subviews are its renderer's views, never another page's. The
// count of views that read it.
int UpdatePageViewVisibility(NSView* view, Class page_class, SEL update, int depth) {
  if (!view || depth > 32) return 0;
  if ([view isKindOfClass:page_class]) {
    if (![view respondsToSelector:update]) return 0;
    [view performSelector:update];
    return 1;
  }
  int count = 0;
  for (NSView* child in [view subviews]) count += UpdatePageViewVisibility(child, page_class, update, depth + 1);
  return count;
}

}  // namespace

extern "C" {

int cmux_shim_create_window(int request, void* parent_view, int width, int height, const char* url,
                            const char* profile_cache_path) {
  if (!parent_view || stopping()) {
    return 0;
  }
  CefWindowInfo info;
  info.SetAsChild((__bridge CefWindowHandle)(__bridge NSView*)parent_view, CefRect(0, 0, width, height));
  info.runtime_style = CEF_RUNTIME_STYLE_CHROME;
  CefBrowserSettings settings;
  settings.background_color = BackgroundColor();
  // cmux draws the hovered link itself (CMUX_SHIM_STATUS_MESSAGE): Chrome's
  // bubble is a child window of the page window, outside the page clip, and
  // showed over other panes.
  settings.chrome_status_bubble = STATE_DISABLED;
  CefRefPtr<CefRequestContext> context = RequestContextFor(profile_cache_path ? profile_cache_path : "");
  return CefBrowserHost::CreateBrowser(info, MakeClient(request), url ? url : "", settings, nullptr, context) ? 1 : 0;
}

int cmux_shim_tab_add(int window_browser_id, const char* url, int index, int activate) {
  if (stopping()) return 0;
  return fork_api().tab_add ? fork_api().tab_add(window_browser_id, url ? url : "", index, activate) : 0;
}

int cmux_shim_tab_duplicate(int browser_id, int window_browser_id, int index) {
  if (stopping()) return 0;
  return fork_api().tab_duplicate ? fork_api().tab_duplicate(browser_id, window_browser_id, index) : 0;
}

int cmux_shim_tab_activate(int browser_id) {
  // The tab's Browser may not exist yet in OnAfterCreated: watch its side
  // panel once it is shown (the fork ignores a Browser it already watches).
  if (fork_api().side_panel_watch) fork_api().side_panel_watch(browser_id);
  return fork_api().tab_activate ? fork_api().tab_activate(browser_id) : 0;
}

int cmux_shim_tab_window_id(int browser_id) {
  return fork_api().tab_window_id ? fork_api().tab_window_id(browser_id) : 0;
}

int cmux_shim_tab_update_visibility(int browser_id) {
  // AppKit views and Chromium's page state: the UI thread only, as the fork's own calls check.
  if (!CefCurrentlyOn(TID_UI)) return 0;
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  if (!browser) return -1;
  // Chromium's private class and method, looked up by name: a Chromium without them reads nothing (0), never crashes.
  Class page_class = NSClassFromString(@"WebContentsViewCocoa");
  SEL update = NSSelectorFromString(@"updateWebContentsVisibility");
  if (!page_class || ![page_class instancesRespondToSelector:update]) return 0;
  // In tree the page's view is in the embedder's container, not in the page window: this browser's own page view,
  // the one that holds its content view (fork API 39, which answers only for a page in tree).
  if (fork_api().browser_in_tree_content_view) {
    id content = (__bridge id)fork_api().browser_in_tree_content_view(browser_id);
    for (NSView* view = [content isKindOfClass:[NSView class]] ? (NSView*)content : nil; view; view = [view superview]) {
      if ([view isKindOfClass:page_class]) return UpdatePageViewVisibility(view, page_class, update, 0);
    }
  }
  // Out of tree the shim cannot reach this browser's own page view: the page window (a Chrome-style browser's handle
  // is a view of its Views window) holds only its active tab's page view, so that one reads. The caller asks only for
  // its window's active tab (CEFRuntime.readPageVisibility): for a background tab it would be another tab's view.
  id handle = (__bridge id)browser->GetHost()->GetWindowHandle();
  if (![handle isKindOfClass:[NSView class]]) return 0;
  NSView* root = ((NSView*)handle).window.contentView ?: (NSView*)handle;
  return UpdatePageViewVisibility(root, page_class, update, 0);
}

void cmux_shim_load_url(int browser_id, const char* url) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) {
    browser->GetMainFrame()->LoadURL(url ? url : "");
  }
}

void cmux_shim_go_back(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) browser->GoBack();
}

void cmux_shim_go_forward(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) browser->GoForward();
}

void cmux_shim_reload(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) browser->Reload();
}

void cmux_shim_reload_ignore_cache(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) browser->ReloadIgnoreCache();
}

int cmux_shim_reload_isolated_agent_chat(int browser_id) {
  const auto reload = fork_api().browser_reload_isolated_agent_chat;
  if (stopping() || browser_id <= 0 || !reload) return 0;
  return reload(browser_id);
}

int cmux_shim_unresponsive_reply(int browser_id, int terminate) {
  CefRefPtr<CefUnresponsiveProcessCallback> callback = TakeUnresponsiveCallback(browser_id);
  if (!callback) {
    return 0;
  }
  if (terminate) {
    callback->Terminate();
  } else {
    callback->Wait();
  }
  return 1;
}

int cmux_shim_renderer_client_ids(int browser_id, int* out, int capacity) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  if (!browser || !out || capacity <= 0) {
    return 0;
  }
  // A frame identifier is "<render process host id>-<frame token>"
  // (frame_util::MakeFrameIdentifier); the host id is the renderer's
  // --renderer-client-id.
  std::vector<CefString> identifiers;
  browser->GetFrameIdentifiers(identifiers);
  int count = 0;
  for (const CefString& identifier : identifiers) {
    const std::string text = identifier.ToString();
    const size_t dash = text.find('-');
    if (dash == std::string::npos || dash == 0) continue;
    int id = 0;
    bool digits = true;
    for (size_t i = 0; i < dash; ++i) {
      if (text[i] < '0' || text[i] > '9' || id > 100000000) {
        digits = false;
        break;
      }
      id = id * 10 + (text[i] - '0');
    }
    if (!digits || id <= 0) continue;
    bool seen = false;
    for (int i = 0; i < count; ++i) {
      if (out[i] == id) {
        seen = true;
        break;
      }
    }
    if (!seen && count < capacity) out[count++] = id;
  }
  return count;
}

void cmux_shim_stop(int browser_id) {
  if (CefRefPtr<CefBrowser> browser = BrowserById(browser_id)) browser->StopLoad();
}

void cmux_shim_set_focus(int browser_id, int focus) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) host->SetFocus(focus != 0);
}

void cmux_shim_set_focus_request_handler(cmux_shim_focus_request_fn handler) {
  host().focus_request = handler;
}

void cmux_shim_set_unhandled_key_handler(cmux_shim_key_fn handler) {
  host().unhandled_key = handler;
}

void cmux_shim_set_zoom_level(int browser_id, double level) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) host->SetZoomLevel(level);
}

void cmux_shim_set_audio_muted(int browser_id, int muted) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) host->SetAudioMuted(muted != 0);
}

void cmux_shim_set_accessibility(int browser_id, int enabled) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id))
    host->SetAccessibilityState(enabled != 0 ? STATE_ENABLED : STATE_DISABLED);
}

int cmux_shim_print(int browser_id) {
  CefRefPtr<CefBrowserHost> host = HostOf(browser_id);
  if (!host) return 0;
  host->Print();
  return 1;
}

int cmux_shim_page_command(int browser_id, int command) {
  int id = 0;
  switch (command) {
    case CMUX_SHIM_PAGE_SAVE_AS: id = 35004; break;    // IDC_SAVE_PAGE
    case CMUX_SHIM_PAGE_CAST: id = 35011; break;       // IDC_ROUTE_MEDIA
    case CMUX_SHIM_PAGE_QR_CODE: id = 35021; break;    // IDC_QRCODE_GENERATOR
    case CMUX_SHIM_PAGE_TRANSLATE: id = 35009; break;  // IDC_SHOW_TRANSLATE
    default: return 0;
  }
  CefRefPtr<CefBrowserHost> host = HostOf(browser_id);
  // Chromium's commands act on the page's Browser (its active tab is the
  // page: the host activates the shown tab), as DevTools' Console does.
  if (!host || !host->CanExecuteChromeCommand(id)) return 0;
  host->ExecuteChromeCommand(id, CEF_WOD_CURRENT_TAB);
  return 1;
}

void cmux_shim_find(int browser_id, int find_id, const char* text, int forward, int match_case, int find_next) {
  // CEF reports its own identifier in OnFindResult; this build ignores the
  // caller's, so Swift matches results by browser and the latest request.
  (void)find_id;
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) {
    host->Find(text ? text : "", forward != 0, match_case != 0, find_next != 0);
  }
}

void cmux_shim_stop_finding(int browser_id, int clear_selection) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) host->StopFinding(clear_selection != 0);
}

void cmux_shim_close(int browser_id) {
  if (CefRefPtr<CefBrowserHost> host = HostOf(browser_id)) {
    MarkHostClose(browser_id);
    // A Chrome-style close still runs beforeunload (TabStripModel): the host
    // close never asks, so a question already showing is answered Leave, and
    // one the page asks during the close too (OnBeforeUnloadDialog).
    AnswerBeforeUnload(browser_id, true);
    host->CloseBrowser(true);
  }
}

int cmux_shim_try_close(int browser_id) {
  CefRefPtr<CefBrowserHost> host = HostOf(browser_id);
  if (!host) return 1;
  // False: beforeunload runs first; the page may ask (BEFORE_UNLOAD_DIALOG)
  // and BEFORE_CLOSE follows only when the close goes on.
  if (!host->TryCloseBrowser()) return 0;
  // Closing now, without a question: the host's own close (DoClose).
  MarkHostClose(browser_id);
  return 1;
}

int cmux_shim_devtools_call(int browser_id, const char* method, const char* params_json) {
  CefRefPtr<CefBrowserHost> host = HostOf(browser_id);
  // A docked DevTools frontend is a browser of its own, not a page browser: a window image asks it for its picture.
  if (!host) {
    if (CefRefPtr<CefBrowser> frontend = DevToolsFrontendById(browser_id)) host = frontend->GetHost();
  }
  const size_t params_size = params_json ? std::strlen(params_json) : 0;
  if (!host || !IsDevToolsMethodName(method) || (params_size > 0 && !IsOneJSONObject(params_json, params_size))) {
    return 0;
  }
  // An explicit id below 2^30 (the raw-send range starts there).
  const int id = NextInternalDevToolsId(browser_id);
  if (!id) return 0;
  // The message CefBrowserHost::ExecuteDevToolsMethod would make, with the
  // host's parameters text as it is. ExecuteDevToolsMethod needs them parsed
  // (CefParseJSON, through UTF-16) into a CefDictionaryValue, which CEF then
  // writes back to JSON: for an app page's script batch that cost 61-104 ms
  // of this thread, the app's main thread (hang records v2.2.9 seq 565,
  // v2.2.10 seq 410). Chromium parses the message once, as for any DevTools
  // client, and its result still reaches OnDevToolsMethodResult
  // (ForwardDevToolsMessage passes ids below 2^30 on).
  const std::string message = DevToolsCallMessage(id, method, params_json, params_size);
  return host->SendDevToolsMessage(message.data(), message.size()) ? id : 0;
}

int cmux_shim_page_call(int browser_id, const char* declaration, const void* texts, size_t texts_size) {
  CefRefPtr<CefBrowserHost> host = HostOf(browser_id);
  if (!host || !declaration || (texts_size > 0 && !texts)) return 0;
  CefRefPtr<CefFrame> frame = host->GetBrowser()->GetMainFrame();
  if (!frame || !frame->IsValid()) return 0;
  // Its done message comes back as this id's DEVTOOLS_RESULT (shim_client.mm), so a caller awaits
  // it as any DevTools call, with its deadline and its browser's close.
  const int id = NextInternalDevToolsId(browser_id);
  if (!id) return 0;
  CefRefPtr<CefProcessMessage> message = CefProcessMessage::Create(kPageCallMessage);
  CefRefPtr<CefListValue> args = message->GetArgumentList();
  args->SetInt(0, id);
  args->SetString(1, declaration);
  // One copy of the bytes; the renderer unpacks them (page_call.h).
  args->SetBinary(2, CefBinaryValue::Create(texts_size > 0 ? texts : "", texts_size));
  frame->SendProcessMessage(PID_RENDERER, message);
  return id;
}

char* cmux_shim_ext_actions(int browser_id, int icon_px) {
  return fork_api().ext_actions ? fork_api().ext_actions(browser_id, icon_px) : nullptr;
}

int cmux_shim_ext_action_run(int browser_id, const char* extension_id, int x, int width) {
  return fork_api().ext_action_run && extension_id ? fork_api().ext_action_run(browser_id, extension_id, x, width) : 0;
}

void cmux_shim_ext_action_hide_popup(int browser_id, const char* extension_id) {
  if (fork_api().ext_action_hide_popup && extension_id) fork_api().ext_action_hide_popup(browser_id, extension_id);
}

void cmux_shim_ext_action_context_menu(int browser_id, const char* extension_id, int screen_x, int screen_y) {
  if (fork_api().ext_action_context_menu && extension_id) {
    fork_api().ext_action_context_menu(browser_id, extension_id, screen_x, screen_y);
  }
}

char* cmux_shim_ext_list(int browser_id) {
  return fork_api().ext_list ? fork_api().ext_list(browser_id) : nullptr;
}

int cmux_shim_ext_set_enabled(int browser_id, const char* extension_id, int enabled) {
  return fork_api().ext_set_enabled && extension_id ? fork_api().ext_set_enabled(browser_id, extension_id, enabled) : 0;
}

int cmux_shim_ext_move_pinned(int browser_id, const char* extension_id, int index) {
  return fork_api().ext_move_pinned && extension_id ? fork_api().ext_move_pinned(browser_id, extension_id, index) : 0;
}

int cmux_shim_ext_reload(int browser_id, const char* extension_id) {
  return fork_api().ext_reload && extension_id ? fork_api().ext_reload(browser_id, extension_id) : 0;
}

int cmux_shim_ext_uninstall(int browser_id, const char* extension_id) {
  return fork_api().ext_uninstall && extension_id ? fork_api().ext_uninstall(browser_id, extension_id) : 0;
}

int cmux_shim_ext_set_pinned(int browser_id, const char* extension_id, int pinned) {
  return fork_api().ext_set_pinned && extension_id ? fork_api().ext_set_pinned(browser_id, extension_id, pinned) : 0;
}

int cmux_shim_ext_open_options(int browser_id, const char* extension_id) {
  return fork_api().ext_open_options && extension_id ? fork_api().ext_open_options(browser_id, extension_id) : 0;
}

int cmux_shim_ext_load_unpacked(int browser_id, const char* path) {
  return fork_api().ext_load_unpacked && path ? fork_api().ext_load_unpacked(browser_id, path) : 0;
}

char* cmux_shim_ext_commands(int browser_id) {
  return fork_api().ext_commands ? fork_api().ext_commands(browser_id) : nullptr;
}

int cmux_shim_ext_command_run(int browser_id, const char* extension_id, const char* command) {
  return fork_api().ext_command_run && extension_id && command
             ? fork_api().ext_command_run(browser_id, extension_id, command)
             : 0;
}

int cmux_shim_tab_move_to_window(int browser_id, int window_browser_id, int index) {
  return fork_api().tab_move_to_window ? fork_api().tab_move_to_window(browser_id, window_browser_id, index) : 0;
}

void cmux_shim_context_menu_done(int token, int command_id, int event_flags) {
  if (CefRefPtr<CefRunContextMenuCallback> callback = TakeMenuCallback(token)) {
    if (command_id < 0) {
      callback->Cancel();
    } else {
      callback->Continue(command_id, static_cast<cef_event_flags_t>(event_flags));
    }
  }
}

char* cmux_shim_tab_navigation_state(int browser_id) {
  return fork_api().tab_navigation_state ? fork_api().tab_navigation_state(browser_id) : nullptr;
}

int cmux_shim_tab_restore_navigation(int browser_id, const char* state) {
  return fork_api().tab_restore_navigation && state ? fork_api().tab_restore_navigation(browser_id, state) : 0;
}

int cmux_shim_navigation_restore_supported(void) {
  return fork_api().tab_navigation_state && fork_api().tab_restore_navigation ? 1 : 0;
}

void cmux_shim_free(char* s) {
  if (s && fork_api().free_string) fork_api().free_string(s);
}

}  // extern "C"

namespace {

// Collects the navigation entries in order (CEF calls the visitor
// synchronously on the UI thread).
class EntryCollector : public CefNavigationEntryVisitor {
 public:
  bool Visit(CefRefPtr<CefNavigationEntry> entry, bool current, int index, int total) override {
    CefRefPtr<CefDictionaryValue> item = CefDictionaryValue::Create();
    item->SetString("url", entry->GetDisplayURL());
    item->SetString("title", entry->GetTitle());
    entries->SetDictionary(entries->GetSize(), item);
    if (current) current_index = index;
    return true;
  }
  CefRefPtr<CefListValue> entries = CefListValue::Create();
  int current_index = -1;
  IMPLEMENT_REFCOUNTING(EntryCollector);
};

}  // namespace

char* cmux_shim_tab_navigation_entries(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  if (!browser) return nullptr;
  CefRefPtr<EntryCollector> collector = new EntryCollector();
  browser->GetHost()->GetNavigationEntries(collector, false);
  CefRefPtr<CefDictionaryValue> root = CefDictionaryValue::Create();
  root->SetInt("current", collector->current_index);
  root->SetList("entries", collector->entries);
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(root);
  return strdup(CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString().c_str());
}

int cmux_shim_tab_go_to_entry(int browser_id, int offset) {
  return fork_api().tab_go_to_offset ? fork_api().tab_go_to_offset(browser_id, offset) : 0;
}
