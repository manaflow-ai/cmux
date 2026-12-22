// C ABI between CmuxNextBrowser (Swift) and libcmux_cef_shim.dylib (C++ over
// the CEF wrapper of the pinned artifact, scripts/cmux-next/cef-manifest.json).
//
// The Swift side never includes this header: it resolves these functions with
// dlsym after it dlopens the shim on the first CEF tab, and mirrors the types
// in CEFShimLibrary.swift. Update both sides together.
//
// ABI identity: the SHA-256 of this file's bytes. build-cef-shim.sh compiles
// it into the shim (cmux_shim_abi_id), and CmuxNextBrowser bundles this file
// as a resource and hashes it (CEFShimABI). Any edit here changes the
// identity on both sides, so there is no number to bump and two parallel
// changes can never merge into the same identity. This file lives in the
// Swift target because SwiftPM resources must be inside the target.
//
// Threading: everything except the schedule callback runs on the main thread,
// which is the CEF UI thread (external message pump).

#ifndef CMUX_CEF_SHIM_H_
#define CMUX_CEF_SHIM_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CMUX_SHIM_EXPORT __attribute__((visibility("default")))

typedef enum {
  CMUX_SHIM_CONTEXT_INITIALIZED = 1,
  // browser_id created; request = token passed to create_window (0 when
  // Chromium created the tab itself); a = Chromium window id (0 while the
  // tab is in no window yet: a popup before Chromium places it);
  // b = opener browser id << 32 | 1 << 16 when the opener's request had a
  // user gesture | the cef_window_open_disposition_t the opener asked for
  // (0 = unknown); s1 = "x,y,width,height" window features of a popup, or "";
  // s2 = the popup's target URL (OnBeforePopup), or "". The opener's pending
  // popup is matched by the new tab's URL; a popup Chromium aborted, or one
  // older than about 1 s, never matches.
  CMUX_SHIM_AFTER_CREATED = 2,
  CMUX_SHIM_BEFORE_CLOSE = 3,
  CMUX_SHIM_ADDRESS = 4,          // s1 = url (main frame)
  CMUX_SHIM_TITLE = 5,            // s1 = title
  CMUX_SHIM_FAVICON = 6,          // s1 = first favicon url or ""
  CMUX_SHIM_LOADING_STATE = 7,    // a = loading | back << 1 | forward << 2; with loading, s1 = the visible
                                  // entry's url (the pending load's when Chrome's omnibox shows it) or ""
  CMUX_SHIM_LOAD_START = 8,       // main frame; s1 = url, a = 1 when the entry came from a POST
  CMUX_SHIM_LOAD_END = 9,         // main frame; a = http status
  CMUX_SHIM_LOAD_ERROR = 10,      // main frame; a = cef_errorcode_t, b = 1 when Chromium shows its certificate
                                  // interstitial for it, s1 = text, s2 = url
  CMUX_SHIM_PROGRESS = 11,        // a = progress * 1000
  CMUX_SHIM_FULLSCREEN = 12,      // a = 1 entering
  CMUX_SHIM_DEVTOOLS_RESULT = 13, // request = message id, a = success, s1 = JSON
  CMUX_SHIM_FIND_RESULT = 14,     // request = find id, a = count, b = active | final << 32
  CMUX_SHIM_CLOSE_REQUESTED = 15, // the page asked to close (window.close)
  CMUX_SHIM_TAB_EVENT = 16,       // request = cmux_tab_event_t, a = window id, b = value
  CMUX_SHIM_POPUP = 17,           // s1 = url, a = WindowOpenDisposition, b = 1 with a user gesture; request -1:
                                  // a link's tab, inserted: a = window, b = AFTER_CREATED's opener packing
  // Reply to an async site call (ABI 3): request = the caller's reply id,
  // a = result (1 success, or the deleted cookie count), s1 = JSON.
  CMUX_SHIM_REPLY = 18,
  // Chromium's page context menu. request = token for
  // cmux_shim_context_menu_done, a/b = x/y in view coordinates (DIPs, top
  // left), s1 = JSON items [{id,label,type,enabled,checked,items?}],
  // s2 = JSON {link_url,source_url,page_url,selection,editable,media_type}.
  CMUX_SHIM_CONTEXT_MENU = 19,
  // DevTools of browser_id (the inspected page) is about to be created. The
  // host calls cmux_shim_devtools_set_placement before returning.
  CMUX_SHIM_DEVTOOLS_WILL_OPEN = 20,
  CMUX_SHIM_DEVTOOLS_OPENED = 21, // a = DevTools browser id, b = 1 docked
  CMUX_SHIM_DEVTOOLS_CLOSED = 22, // a = DevTools browser id
  // The tab's renderer process ended unexpectedly (Chromium's "Aw, Snap!").
  // a = cef_termination_status_t, b = error code (exit code or signal),
  // s1 = Chromium's error string.
  CMUX_SHIM_RENDER_TERMINATED = 23,
  // The renderer stopped processing input for 15 s (hang monitor). The host
  // answers with cmux_shim_unresponsive_reply; until then Chromium waits.
  CMUX_SHIM_RENDER_UNRESPONSIVE = 24,
  // The renderer answers again after RENDER_UNRESPONSIVE.
  CMUX_SHIM_RENDER_RESPONSIVE = 25,
  // A Chromium command that opens a window of Chromium's own (New Window,
  // New Incognito Window, Task Manager, feedback, guest profile, Move Tab to
  // New Window, app windows). The shim blocked it; request = the IDC_*
  // command id (chrome/app/chrome_command_ids.h).
  CMUX_SHIM_CHROME_COMMAND = 26,
  // The navigation guard (cmux_shim_set_navigation_guard) cancelled a
  // main-frame navigation that would leave the tab's store. s1 = url,
  // a = 1 for a redirect. The host re-creates the tab in the other store.
  CMUX_SHIM_NAVIGATION_REROUTE = 27,
  // The page did not handle a key down (CefKeyboardHandler::OnKeyEvent
  // after the renderer): Escape without modifiers (a popup panel closes on
  // it), or a letter A-Z without Command, Control or Option while no
  // editable field has focus (single-key page shortcuts). a = Windows key
  // code (0x1B, or 0x41-0x5A), b = 1 when Shift was down.
  CMUX_SHIM_KEY_UNHANDLED = 28,
  // An extension install or permission prompt (fork API 12): request =
  // prompt id (0 = "installed" notice, no reply), s1 = JSON (cef_cmux.h,
  // cmux_install_prompt_handler_t). Answer with cmux_shim_install_prompt_reply.
  CMUX_SHIM_INSTALL_PROMPT = 29,
  // chrome.omnibox suggestions (fork API 12): request = the request id of
  // cmux_shim_omnibox_input CHANGED, s1 = extension id, s2 = JSON
  // [{"content","description","deletable","styles":[{"offset","style"}]}].
  CMUX_SHIM_OMNIBOX_SUGGESTIONS = 30,
  // Focus left the page (CefFocusHandler::OnTakeFocus): Tab past the last
  // element (a = 1) or Shift-Tab past the first (a = 0).
  CMUX_SHIM_TAKE_FOCUS = 31,
  // A DevTools protocol message of browser_id
  // (CefDevToolsMessageObserver::OnDevToolsMessage). s1 = the raw JSON
  // message. Two kinds come here: every reply to cmux_shim_devtools_send
  // (its "id" is >= 2^30; it never also arrives as DEVTOOLS_RESULT), and,
  // while cmux_shim_devtools_watch_events is on for browser_id, every
  // protocol event (a message without "id", for example
  // Runtime.bindingCalled). Replies to cmux_shim_devtools_call stay
  // DEVTOOLS_RESULT only.
  CMUX_SHIM_DEVTOOLS_EVENT = 32,
  // A watched preference changed (cmux_shim_pref_watch). browser_id = 0,
  // s1 = the preference name, s2 = the profile cache path.
  CMUX_SHIM_PREF_CHANGED = 33,
  // Downloads (CefDownloadHandler). Every download Chromium starts (a page's
  // download, Option-click, cmux_shim_download_url) waits for the host's
  // path: the host answers DOWNLOAD_STARTED with cmux_shim_download_continue
  // (during the event or later). request = the shim's download token (one
  // per download, never reused; Chromium's own ids repeat across profiles),
  // browser_id = the tab, or 0. STARTED: a = total bytes (-1 unknown),
  // s1 = the original url, s2 = Chromium's suggested file name.
  CMUX_SHIM_DOWNLOAD_STARTED = 34,
  // a = received bytes, b = total bytes (-1 unknown), s1 = bytes per second
  // (decimal), s2 = "paused" or "".
  CMUX_SHIM_DOWNLOAD_PROGRESS = 35,
  // Once per download: a = 1 complete, 2 cancelled, 3 interrupted;
  // b = cef_download_interrupt_reason_t; s1 = the full path ("" if none).
  CMUX_SHIM_DOWNLOAD_DONE = 36,
  // A sign-in tab (cmux_shim_set_auth_callback) navigated its main frame to
  // the session's callback. The shim cancelled the navigation before it
  // loaded; s1 = the callback url.
  CMUX_SHIM_AUTH_CALLBACK = 37,
  // A main-frame navigation to a local file cmux shows elsewhere (Markdown,
  // or H.264/HEVC or AAC media this build cannot decode;
  // CEFShim/src/local_file_handoff.h). The shim cancelled it; s1 = url. The
  // host opens the file in cmux's markdown page or a WebKit tab.
  CMUX_SHIM_LOCAL_FILE_HANDOFF = 38,
  // The chrome.bookmarks bridge (fork API 22): s1 = one cmux_bookmarks_observe
  // event (JSON), s2 = the profile cache path. Every persistent profile is
  // watched once its request context is initialized; {"op": "loaded"} asks
  // the host to sync (cmux_shim_bookmarks_sync).
  CMUX_SHIM_BOOKMARKS_EVENT = 39,
  // A main-frame navigation to a scheme neither Chromium nor cmux loads
  // (mailto:, an app's own scheme; CEFShim/src/external_url.h). The shim
  // cancelled it; s1 = url, a = 1 when the user's gesture started it. The
  // host opens it in its app or asks first (BrowserExternalApps).
  CMUX_SHIM_EXTERNAL_URL = 40,
  // A page asks for a permission the host decides (location;
  // CEFShim/src/shim_permissions.mm). Chromium waits for
  // cmux_shim_permission_continue (during the event or later). request =
  // the prompt's token, a = the cef_permission_request_types_t bits,
  // s1 = the requesting origin.
  CMUX_SHIM_PERMISSION_PROMPT = 41,
  // Chromium ended a waiting PERMISSION_PROMPT itself (the page navigated or
  // closed); request = its token. Not sent after the host's answer.
  CMUX_SHIM_PERMISSION_DISMISSED = 42,
  // Chromium's password manager asks to save or update a sign-in (fork API
  // 20; Chromium's bubble does not show). request = prompt id, s1 = JSON
  // {"prompt_id","browser_id","kind": "save" | "update" | "gone","origin",
  // "username","other_usernames_count"}; never the password. "gone": the
  // tab navigated or closed and the prompt can no longer be answered.
  // Answer once with cmux_shim_password_prompt_answer.
  CMUX_SHIM_PASSWORD_PROMPT = 43,
  // The page's beforeunload asks before it unloads (a navigation, a reload,
  // or a close the host started with cmux_shim_try_close); Chromium's own
  // dialog does not show. request = the question's token, a = 1 for a
  // reload. Chromium waits for cmux_shim_before_unload_reply (Leave or
  // Stay). A close by cmux_shim_close or cmux_shim_close_all never asks.
  CMUX_SHIM_BEFORE_UNLOAD_DIALOG = 44,
  // Chromium ended a waiting BEFORE_UNLOAD_DIALOG itself (the renderer
  // ended, the page navigated or closed). Not sent after the host's answer.
  CMUX_SHIM_BEFORE_UNLOAD_DISMISSED = 45,
  // A cmux-page:// page asks for one of its dynamic paths
  // (cmux_shim_page_scheme_add_first_party_dynamic). request = token,
  // s1 = the full URL, s2 = the request's Range header (empty when none).
  // Chromium waits for cmux_shim_page_resource_respond (or _respond_ranged)
  // (during the event or later); a request the page cancels drops it.
  CMUX_SHIM_PAGE_RESOURCE = 46,
  // A drag of files from outside the app entered a page (CefDragHandler::
  // OnDragEnter); s1 = JSON array of the files' absolute paths. The page
  // still gets the drag.
  CMUX_SHIM_PAGE_DRAG_ENTER = 47,
  // A page opened a file chooser (<input type=file>, a save picker): browser_id;
  // request = the dialog id for cmux_shim_file_dialog_answer; a = mode (0 open
  // one file, 1 open several, 2 a folder, 3 save); s1 = accept types one per
  // line (MIME types and ".ext"); s2 = the default path or file name. Chromium
  // shows no panel; a closed or crashed browser cancels it.
  CMUX_SHIM_FILE_DIALOG = 48,
  // 49 (PAGE_MESSAGE) and 50 (EVALUATE_RESULT) come from the fork (API 29).
  // The text Chromium shows for the hovered link (CefDisplayHandler::
  // OnStatusMessage): s1 = the text, "" when the pointer left the link. The
  // shim turns Chrome's own status bubble off (chrome_status_bubble), so the
  // host draws this inside the tab's pane.
  CMUX_SHIM_STATUS_MESSAGE = 51,
  // A server answered 401 and Chromium asks for a user name and password
  // (CefRequestHandler::GetAuthCredentials; a proxy's challenge keeps
  // Chromium's default). request = the token, a = 1 when the page is https,
  // s1 = the host (host:port when not the default port), s2 = the realm.
  // Chromium waits for cmux_shim_auth_continue.
  CMUX_SHIM_AUTH_PROMPT = 52,
  // A page's alert, confirm or prompt (only after cmux_shim_set_js_dialogs(1);
  // Chromium's own dialog does not show). request = the question's token,
  // a = 0 alert, 1 confirm, 2 prompt; s1 = the asking origin's URL; s2 = JSON
  // {"message","default"}. Chromium waits for cmux_shim_js_dialog_reply.
  CMUX_SHIM_JS_DIALOG = 53,
  // Chromium ended the browser's waiting JS_DIALOG questions itself (the
  // renderer ended, the page navigated or closed). Not sent after an answer.
  CMUX_SHIM_JS_DIALOG_DISMISSED = 54,
} cmux_shim_event_kind_t;

typedef enum {
  CMUX_SHIM_DEVTOOLS_SHOW = 1,        // open, or focus the open DevTools
  CMUX_SHIM_DEVTOOLS_CONSOLE = 2,     // Chromium's IDC_DEV_TOOLS_CONSOLE
  CMUX_SHIM_DEVTOOLS_INSPECT = 3,     // Chromium's IDC_DEV_TOOLS_INSPECT (element picker)
  CMUX_SHIM_DEVTOOLS_INSPECT_AT = 4,  // inspect the element at (x, y), view coordinates
  CMUX_SHIM_DEVTOOLS_CLOSE = 5,
} cmux_shim_devtools_command_t;

// Chromium's page commands that cmux names in its palette and menus
// (cmux_shim_page_command). The shim maps each to its Chromium command id
// (chrome/app/chrome_command_ids.h), so the host names none of them.
typedef enum {
  CMUX_SHIM_PAGE_SAVE_AS = 1,    // IDC_SAVE_PAGE: Chromium's Save Page As panel
  CMUX_SHIM_PAGE_CAST = 2,       // IDC_ROUTE_MEDIA: the Cast dialog
  CMUX_SHIM_PAGE_QR_CODE = 3,    // IDC_QRCODE_GENERATOR: the QR code bubble for the page
  CMUX_SHIM_PAGE_TRANSLATE = 4,  // IDC_SHOW_TRANSLATE: the Translate bubble
} cmux_shim_page_command_t;


// Any thread. Swift moves it to the main run loop timer.
typedef void (*cmux_shim_schedule_fn)(void* ctx, int64_t delay_ms);
// Main thread. Strings are never NULL and are valid for the duration of the
// call. Plain parameters (no struct) so Swift needs no layout assumptions.
typedef void (*cmux_shim_event_fn)(void* ctx,
                                   int kind,
                                   int browser_id,
                                   int request,
                                   int64_t a,
                                   int64_t b,
                                   const char* s1,
                                   const char* s2);
// Main thread, before the page sees a key down. ns_event is an NSEvent*.
// Return 1 when the host consumed it.
typedef int (*cmux_shim_key_fn)(void* ctx, int browser_id, void* ns_event);
// Main thread, possibly inside a Chromium navigation (fork API 8). Chromium
// wants a window of its own, or a tab with no window to hold it: a link or
// window.open that opens a new window or popup, a link from a chrome://
// page, chrome.windows.create, a Browser Chromium created by itself.
// kind = cmux_window_request_kind_t of the fork (0 tab, 1 window, 2 popup,
// 3 incognito, 4 app); disposition = the requested
// cef_window_open_disposition_t; source_browser_id = the tab that asked, or
// 0; x/y/width/height are valid when has_bounds (screen DIPs); user_gesture
// = 1 when a user gesture caused the request (a click, not a script); profile_path
// = the Chromium profile directory. Return the browser id of a tab whose
// window gets the new tab, or 0 to open nothing in Chromium. Must not
// create or close browsers.
typedef int (*cmux_shim_window_request_fn)(void* ctx,
                                           int kind,
                                           int disposition,
                                           int source_browser_id,
                                           int has_bounds,
                                           int x,
                                           int y,
                                           int width,
                                           int height,
                                           int user_gesture,
                                           const char* url,
                                           const char* profile_path);
// Main thread, when Chromium asks to focus a page (CefFocusHandler::
// OnSetFocus; source = cef_focus_source_t, 0 navigation, 1 system). CEF
// asks after every navigation it starts (a new browser's first load,
// cmux_shim_load_url); cmux_shim_set_focus(id, 1) asks as system inside
// that call. Return 1 to let the page take focus, 0 to refuse.
typedef int (*cmux_shim_focus_request_fn)(void* ctx, int browser_id, int source);


// SHA-256 (64 lowercase hex digits) of this header as the shim was built.
CMUX_SHIM_EXPORT const char* cmux_shim_abi_id(void);

// Loads the framework (dlopen) and binds the fork API. Returns 1 on success;
// on failure writes a message into err.
CMUX_SHIM_EXPORT int cmux_shim_load(const char* framework_binary, char* err, size_t err_len);
// cmux_cef_api_version() of the fork, or 0 for stock CEF.
CMUX_SHIM_EXPORT int cmux_shim_fork_api_version(void);
// Turns on extensions.ui.developer_mode in every profile the shim creates.
// Chromium disables unpacked (--load-extension) extensions without it.
// Development and verification only; call before cmux_shim_initialize.
CMUX_SHIM_EXPORT void cmux_shim_set_extension_developer_mode(int enabled);
// Chromium's default search provider in every profile, incognito included,
// now and for profiles made later: template_url_json is
// default_search_provider_data.template_url_data as JSON (browser.searchEngine);
// NULL or "" restores Chromium's own default. UI thread.
CMUX_SHIM_EXPORT void cmux_shim_set_default_search(const char* template_url_json);
// Chrome enterprise policies Chromium reads natively (CefSettings.chrome_policy_id):
// a managed preference domain such as "com.google.Chrome", read the way Chrome
// reads it (forced values mandatory, others recommended). NULL or "" reads none.
// Call before cmux_shim_initialize; later calls do nothing.
// plans/cmux-next/chrome-enterprise-policy-DESIGN.md.
CMUX_SHIM_EXPORT void cmux_shim_set_chrome_policy_id(const char* policy_id);
// Where Chromium looks first for locale paks (CefSettings.locales_dir_path): a folder of
// "<catalog>.lproj/locale.pak" outside the signed framework, the person's language pack
// downloaded on first use (CMUX-570). A catalog missing there is read from the framework,
// whose "en" always stays. NULL or "" reads the framework only. Call before
// cmux_shim_initialize; later calls do nothing.
CMUX_SHIM_EXPORT void cmux_shim_set_locales_dir(const char* dir);
// The keychain item Chromium keeps its cookie and password key in (fork API 25,
// cmux_set_keychain_item): cmux's own item, never the "Chromium Safe Storage"
// item every Chromium build shares, which belongs to whichever app made it first
// (Chromium.app, another Chromium-based app) and so makes macOS ask "cmux wants to
// use your confidential information stored in Chromium Safe Storage". Returns 1
// when the fork took the item; 0 when it has no such call or refused the names
// (the shared names, an empty account), and the caller must then not let
// Chromium near the real keychain. Call after cmux_shim_load, before
// cmux_shim_initialize.
CMUX_SHIM_EXPORT int cmux_shim_set_keychain_item(const char* service, const char* account);
// Fork API 44 (CMUX-2534): macOS Secure Enclave keychain access group for DBSC
// unexportable keys ("<team id>.<bundle id>"). Call before cmux_shim_initialize.
// Returns 1 when accepted by the fork, 0 when unsupported or called too late.
CMUX_SHIM_EXPORT int cmux_shim_set_unexportable_key_access_group(const char* group);
// Fork API 44 (CMUX-2534): returns 1 if Chromium's unexportable key provider
// (Secure Enclave on macOS) is supported for DBSC, 0 if unavailable, -1 if
// unsupported by the fork or called off the UI thread.
CMUX_SHIM_EXPORT int cmux_shim_dbsc_is_supported(void);
// Page background before the first paint and for documents without one
// (CefSettings.background_color and CefBrowserSettings.background_color),
// as opaque 0xAARRGGBB; 0 keeps Chromium's default. Browsers created after
// the call use it; call before cmux_shim_initialize so tabs the fork adds
// (cmux_shim_tab_add) fall back to it too.
CMUX_SHIM_EXPORT void cmux_shim_set_background_color(unsigned int argb);
// Fork API 12: browser_id's own page background (0xAARRGGBB), kept across
// tab moves and popups; later theme changes (cmux_shim_set_background_color)
// no longer repaint it. Returns 0 when the fork lacks the call.
CMUX_SHIM_EXPORT int cmux_shim_browser_set_background_color(int browser_id, unsigned int argb);
// Fork API 17: browser_id's page is see-through (transparent 1): where the
// document draws no background of its own (and before its first paint) the
// parent view under the page window shows, as under a WebKit view that draws
// no background. 0 gives the page its background color back. Kept across
// navigations and tab moves. Returns 0 when the fork lacks the call.
CMUX_SHIM_EXPORT int cmux_shim_tab_set_transparent_background(int browser_id, int transparent);
// Fork API 26: layer hosting. enabled 1 moves browser_id's page pixels into
// a Core Animation context and returns its CAContextID (> 0), which the
// embedder shows with a CALayerHost in the parent view's layer tree; the page
// window stays as a transparent input target. 0 turns it off. Returns 0 when
// off, when the fork lacks the call, or when the browser has no page window.
// 1: file choosers come to the host as CMUX_SHIM_FILE_DIALOG (it must answer
// each); 0 (the default): Chromium shows its own panel. UI thread.
CMUX_SHIM_EXPORT void cmux_shim_set_file_dialogs(int enabled);
// 1: browser_id's file choosers come to the host (as above) whatever
// cmux_shim_set_file_dialogs says; 0 (the default) leaves them to it. Only
// the cmux pages that record the person's pick ask for it; every other page
// keeps Chromium's own panel and its accept filters. Forgotten when the
// browser closes. UI thread.
CMUX_SHIM_EXPORT void cmux_shim_browser_set_file_dialogs(int browser_id, int enabled);
// Answers a CMUX_SHIM_FILE_DIALOG: `paths` are absolute paths, one per line
// (NULL or "" cancels); `multiple` 0 keeps only the first (open one, save).
// Returns 0 when the id is unknown or already answered. UI thread.
CMUX_SHIM_EXPORT int cmux_shim_file_dialog_answer(int dialog_id, int multiple, const char* paths);
CMUX_SHIM_EXPORT unsigned int cmux_shim_browser_set_layer_hosting(int browser_id, int enabled);
// Fork API 27: how long (ms) a resize of browser_id's page window may hold
// this app's Core Animation commit for Chromium's frame at the new size; 0
// never holds it (the fork's default). Returns 0 when the fork lacks the call
// or the browser has no page window.
CMUX_SHIM_EXPORT int cmux_shim_browser_set_resize_sync(int browser_id, int timeout_ms);
// Fork API 32 (fork version >= 34 on the Chromium 157 line): window frame
// sync. Gives browser_id's page compositor a send right of fence_port, a Core
// Animation fence this app made on its window's context in the turn that
// resized the page's view (-[CAContext createFencePort]). The GPU sets it on
// the commit of the page's first frame at the compositor's new size, so that
// frame and this app's commit show together, or drops it after timeout_ms.
// done(context, presented) runs once on the UI thread when this returned 1.
// The caller keeps its own right and drops it at done or its own deadline.
// Returns 0 when the fork lacks the call or took no fence. UI thread only.
CMUX_SHIM_EXPORT int cmux_shim_browser_resize_fence(int browser_id, unsigned int fence_port, int timeout_ms,
                                                    void (*done)(void* context, int presented), void* context);
// Fork API 30: the helper-app browser process (plans/cmux-next/cef-helper-app-DESIGN.md).
// Each returns 0 (or does nothing) when the fork lacks the call; the fork's
// include/cef_cmux.h documents the semantics. UI thread only unless noted.
//
// Detached hosting: a layer-hosted page window that never orders in, visible
// to Chromium while the parent view shows; input only by forwarding.
CMUX_SHIM_EXPORT int cmux_shim_browser_set_detached_hosting(int browser_id, int enabled);
// Fork API 39: in-tree pages (plans/cmux-next/in-tree-pages.md). UI thread only; NULL, 0 or -1 when the fork
// lacks the call or off the UI thread.
// Puts the page's WebContentsViewCocoa as the bottom subview of container_view (an NSView* in the parent view's
// window, or in none yet), frame = bounds; the page window goes headless. Returns the page NSView (unretained),
// NULL when refused. NULL container ends it (the page window is a child again).
CMUX_SHIM_EXPORT void* cmux_shim_browser_set_in_tree_hosting(int browser_id, void* container_view);
// The current main-frame RenderWidgetHostViewCocoa (unretained); it changes with the renderer: re-query, never cache.
CMUX_SHIM_EXPORT void* cmux_shim_browser_in_tree_content_view(int browser_id);
// 0: the headless widget's compositor is stopped (expected); 1: it still draws; -1: not in tree.
CMUX_SHIM_EXPORT int cmux_shim_browser_in_tree_widget_drawing(int browser_id);
// Fork API 40: after a layout resized an in-tree page, its compositor's frame at that size starts now instead of
// at its next BeginFrame. Never waits: 1 it began one, 0 it declined (a frame unacked, nothing to commit), -1 not
// in tree, off the UI thread or no such call.
CMUX_SHIM_EXPORT int cmux_shim_browser_in_tree_draw_now(int browser_id);
// The key state of a detached page (page focus without a key window).
CMUX_SHIM_EXPORT int cmux_shim_browser_set_embedder_active(int browser_id, int active);
// Fork API 35: draw on input. With `enabled`, each key event the browser's page
// acknowledges asks its window's display for a BeginFrame at once, in place of
// the next vsync's. 1 when the fork took it, 0 when it lacks the call.
CMUX_SHIM_EXPORT int cmux_shim_browser_set_draw_on_input(int browser_id, int enabled);
// Fork API 35: frames draw on input drew for a key on that page since the mode
// turned on, or -1 when the fork lacks the call. A bench reads it to tell a live
// mode from an inert one: below API 35 there is no call at all, so a toggle read
// as on measures the same path as off (cmux#45709 shipped against a pin at API 45).
CMUX_SHIM_EXPORT int cmux_shim_draw_on_input_key_frames(int browser_id);
// Runs fn(context) on Chromium's UI thread from its user-input queue (highest
// priority). Any thread.
CMUX_SHIM_EXPORT int cmux_shim_post_user_input_task(void (*fn)(void* context), void* context);
// A wheel event with scroll and momentum phases (NSEventPhase-like values:
// 0 none, 1 may begin, 2 began, 3 changed, 4 ended, 5 cancelled); (x, y) in
// the page view's points, top left origin; (dx, dy) pixels as NSEvent
// scrollingDeltaX/Y; modifiers are cef_event_flags_t.
CMUX_SHIM_EXPORT int cmux_shim_browser_send_wheel(int browser_id, double x, double y, double dx, double dy,
                                                  int precise, int phase, int momentum_phase, int modifiers);
// Watches the page's text input state for an NSTextInputClient. `state`
// points at the fork's cmux_text_input_state_t (include/cef_cmux.h), valid
// only during the call. fn NULL stops the watch.
CMUX_SHIM_EXPORT int cmux_shim_browser_text_input_watch(int browser_id,
                                                        void (*fn)(void* context, int browser_id, const void* state),
                                                        void* context);
// The page view's remote accessibility token (returns its length; copies it
// when capacity is enough); sets the embedder's parent and window tokens.
CMUX_SHIM_EXPORT int cmux_shim_browser_accessibility_token(int browser_id, int embedder_pid,
                                                           const uint8_t* parent_token, int parent_token_length,
                                                           const uint8_t* window_token, int window_token_length,
                                                           uint8_t* out, int capacity);
// Page drags go to fn (the fork's cmux_drag_source_t) instead of an AppKit
// drag session; NULL restores Chromium's.
CMUX_SHIM_EXPORT void cmux_shim_set_drag_source_handler(void (*fn)(void* context, int browser_id, const void* drag),
                                                        void* context);
// Ends the page's drag with the destination's NSDragOperation.
CMUX_SHIM_EXPORT int cmux_shim_browser_drag_source_ended(int browser_id, double x, double y, double screen_x,
                                                         double screen_y, int operation);
// The page's own drag came back over the page: a drop target drag with the
// page's data; continue with the DragTarget* calls.
CMUX_SHIM_EXPORT int cmux_shim_browser_drag_target_enter_source(int browser_id, int x, int y,
                                                                int allowed_operations, int modifiers);
// The page chrome://newtab shows when no extension overrides the New Tab
// page (fork API 12); NULL or "" keeps Chromium's. Any time, also before
// cmux_shim_initialize. The ADDRESS event reports "chrome://newtab/" for a
// New Tab page, whatever URL it loaded.
CMUX_SHIM_EXPORT void cmux_shim_set_new_tab_page_url(const char* url);
// Adds a folder Chromium searches for native messaging host manifests after
// its own (fork API 12), in call order. user_level = 1 for a per-user folder
// (skipped when policy forbids user-level hosts). Returns 0 when the fork
// cannot (after initialize) or the path is empty.
CMUX_SHIM_EXPORT int cmux_shim_add_native_messaging_dir(const char* path, int user_level);
// Returns 1 when NSApp conforms to CefAppProtocol and implements its
// methods (the host app's NSApplication subclass must), 0 otherwise. The shim
// no longer patches NSApp. Check before cmux_shim_initialize.
CMUX_SHIM_EXPORT int cmux_shim_prepare_application(void);
// CefInitialize with external_message_pump. CONTEXT_INITIALIZED arrives
// before this returns. Returns 1 on success.
//   framework_dir     .../Chromium Embedded Framework.framework
//   main_bundle_path  the .app
//   subprocess_path   base helper executable
//   log_file          NULL = CEF default
//   log_severity      cef_log_severity_t, 0 = default
//   locale            CefSettings.locale (Chromium name, "en-US"); NULL = CEF default
//   accept_languages  accept_language_list for CefSettings and every
//                     request context ("ja,en-US,en"); NULL = CEF default
//   switches          "name" or "name=value", NULL terminated
CMUX_SHIM_EXPORT int cmux_shim_initialize(const char* framework_dir,
                                          const char* main_bundle_path,
                                          const char* subprocess_path,
                                          const char* root_cache_path,
                                          const char* log_file,
                                          int log_severity,
                                          const char* locale,
                                          const char* accept_languages,
                                          const char* const* switches,
                                          void* ctx,
                                          cmux_shim_schedule_fn schedule,
                                          cmux_shim_event_fn event,
                                          cmux_shim_key_fn key);
CMUX_SHIM_EXPORT void cmux_shim_do_work(void);

// Creates a Chrome-style browser whose Chromium window tracks parent_view
// (NSView*). profile_cache_path selects a request context (NULL = global).
// AFTER_CREATED with `request` follows. Returns 1 if creation started.
CMUX_SHIM_EXPORT int cmux_shim_create_window(int request,
                            void* parent_view,
                            int width,
                            int height,
                            const char* url,
                            const char* profile_cache_path);
// Fork tab API; 0 on failure.
CMUX_SHIM_EXPORT int cmux_shim_tab_add(int window_browser_id, const char* url, int index, int activate);
// A user-owned copy of `browser_id`, added in the background to the window
// of `window_browser_id` at `index` (-1 = end) (cmux_tab_duplicate, fork
// API 16): same profile, back/forward history and a sessionStorage
// snapshot, its own BrowsingInstance, no opener, password filling on.
// OnAfterCreated runs before it returns. The copy's browser id, or 0 (also
// when the fork lacks the call).
CMUX_SHIM_EXPORT int cmux_shim_tab_duplicate(int browser_id, int window_browser_id, int index);
CMUX_SHIM_EXPORT int cmux_shim_tab_activate(int browser_id);
// Back/Forward menu entries. JSON {"current": index, "entries": [{"url",
// "title"}]} (display URLs), freed with cmux_shim_free; NULL for an unknown
// browser. Works on every fork.
CMUX_SHIM_EXPORT char* cmux_shim_tab_navigation_entries(int browser_id);
// One history navigation to the entry `offset` from the current one
// (negative = back). 1 when it went; 0 on forks before API 14.
CMUX_SHIM_EXPORT int cmux_shim_tab_go_to_entry(int browser_id, int offset);
CMUX_SHIM_EXPORT int cmux_shim_tab_window_id(int browser_id);
// A page view reads its visibility again, as Chromium does when a page view
// moves into a window, hides or shows, or its window's occlusion changes
// (-[WebContentsViewCocoa updateWebContentsVisibility]): hidden in no window or
// under a hidden view, occluded in an occluded window, else visible. For a page
// a DevTools freeze hid (Page.setWebLifecycleState frozen calls WasHidden; its
// thaw does not show it again). In tree, browser_id's own page view; out of tree,
// the page view its page window shows, its active tab's: call it only for the
// window's active tab, since for a background tab that is another page's view.
// The number of page views that read it (0: none, off the UI thread, or
// Chromium's class or method is missing), -1 for an unknown browser.
CMUX_SHIM_EXPORT int cmux_shim_tab_update_visibility(int browser_id);

CMUX_SHIM_EXPORT void cmux_shim_load_url(int browser_id, const char* url);
CMUX_SHIM_EXPORT void cmux_shim_go_back(int browser_id);
CMUX_SHIM_EXPORT void cmux_shim_go_forward(int browser_id);
CMUX_SHIM_EXPORT void cmux_shim_reload(int browser_id);
// Chrome's Hard Reload: the current entry again, every resource fetched past the cache.
CMUX_SHIM_EXPORT void cmux_shim_reload_ignore_cache(int browser_id);
CMUX_SHIM_EXPORT void cmux_shim_stop(int browser_id);
CMUX_SHIM_EXPORT void cmux_shim_set_focus(int browser_id, int focus);
// Without a handler every focus request wins (CEF's default).
CMUX_SHIM_EXPORT void cmux_shim_set_focus_request_handler(cmux_shim_focus_request_fn handler);
// Main thread, after the page left a Command or Control key down unhandled
// (CefKeyboardHandler::OnKeyEvent: no preventDefault). Return 1 when the host
// ran a shortcut it held back for the page (cmux Find after a page without
// its own); Chromium's own handling of the key then stops. Without a handler
// the key goes on to Chromium.
CMUX_SHIM_EXPORT void cmux_shim_set_unhandled_key_handler(cmux_shim_key_fn handler);
CMUX_SHIM_EXPORT void cmux_shim_set_zoom_level(int browser_id, double level);
// CefBrowserHost::SetAudioMuted: 1 mutes every sound of the page (media, Web Audio, every
// frame and process; Chrome's Mute site), 0 unmutes it. Kept across navigations.
CMUX_SHIM_EXPORT void cmux_shim_set_audio_muted(int browser_id, int muted);
// CefBrowserHost::SetAccessibilityState: 1 builds the page's accessibility tree (an assistive
// client asked for the app's), 0 turns it off.
CMUX_SHIM_EXPORT void cmux_shim_set_accessibility(int browser_id, int enabled);
// File > Print… (CefBrowserHost::Print): Chromium's print preview over the
// page, as the page's own window.print(). Returns 0 when the browser is gone.
CMUX_SHIM_EXPORT int cmux_shim_print(int browser_id);
// Main thread. Runs a cmux_shim_page_command_t on browser_id's page, as the
// row of Chromium's page menu does. Returns 1 when it ran, 0 when browser_id
// is gone, the command is unknown or Chromium cannot run it on this page now.
CMUX_SHIM_EXPORT int cmux_shim_page_command(int browser_id, int command);
// FIND_RESULT events carry `find_id`.
CMUX_SHIM_EXPORT void cmux_shim_find(int browser_id, int find_id, const char* text, int forward, int match_case, int find_next);
CMUX_SHIM_EXPORT void cmux_shim_stop_finding(int browser_id, int clear_selection);
// Closes the browser without asking: a beforeunload question is answered
// Leave (quit, a replaced page, a tab the daemon removed).
CMUX_SHIM_EXPORT void cmux_shim_close(int browser_id);
// A person's close (CefBrowserHost::TryCloseBrowser): returns 1 when the
// browser closes now without a question (or is gone), 0 when its
// beforeunload runs first. After 0 the page may ask (BEFORE_UNLOAD_DIALOG);
// BEFORE_CLOSE follows only if the close goes on, and nothing follows when
// the person stays. Calling it again while it waits is ignored by Chromium.
CMUX_SHIM_EXPORT int cmux_shim_try_close(int browser_id);
// Answers BEFORE_UNLOAD_DIALOG `token` (accept = 1: Leave or Reload).
// Returns 0 when the token is unknown or already answered.
CMUX_SHIM_EXPORT int cmux_shim_before_unload_reply(int token, int accept);
// 1: a page's alert, confirm and prompt come to the host as
// CMUX_SHIM_JS_DIALOG (it must answer each); 0 (the default): Chromium shows
// its own. The host turns it on with in-tree pages. UI thread.
CMUX_SHIM_EXPORT void cmux_shim_set_js_dialogs(int enabled);
// Answers JS_DIALOG `token`: accept 1 is OK, 0 Cancel; `text` is a prompt's
// answer (ignored otherwise; NULL is ""). Returns 0 when the token is
// unknown or already answered.
CMUX_SHIM_EXPORT int cmux_shim_js_dialog_reply(int token, int accept, const char* text);
// DevTools protocol message ids. Raw sends (cmux_shim_devtools_send) and
// shim-internal calls (cmux_shim_devtools_call, the DevTools calls of a CEF
// tab) share ONE id space per browser. Raw sends use ids >= 2^30
// (1073741824) up to INT32_MAX; shim-internal calls use ids below 2^30,
// which the shim assigns.
//
// Runs a DevTools method in process; DEVTOOLS_RESULT carries the returned id
// (always below 2^30). Returns 0 when the browser is gone, params_json is not
// a JSON object, or the browser used up its internal ids.
CMUX_SHIM_EXPORT int cmux_shim_devtools_call(int browser_id, const char* method, const char* params_json);
// Calls `declaration` (a JavaScript function text) in the main frame's main
// world with one argument, the array of texts packed in `texts` (each a
// 32-bit little-endian byte length, then its UTF-8 bytes), as a process
// message to the page's renderer (CEFShim/src/page_call.h): Chromium parses
// no DevTools envelope on this thread. Its answer is a DEVTOOLS_RESULT with
// the returned id (from the internal id space above): success when the
// function ran. Returns 0 when the browser or its main frame is gone.
CMUX_SHIM_EXPORT int cmux_shim_page_call(int browser_id, const char* declaration, const void* texts, size_t texts_size);
// enabled != 0: DevTools protocol events of browser_id go to the host as
// CMUX_SHIM_DEVTOOLS_EVENT (raw JSON); 0 stops them. Events flow only for
// domains the host turned on (with cmux_shim_devtools_send or
// cmux_shim_devtools_call). Closing the browser stops them.
CMUX_SHIM_EXPORT void cmux_shim_devtools_watch_events(int browser_id, int enabled);
// Sends one raw DevTools protocol message (CefBrowserHost::
// SendDevToolsMessage): a JSON object with its own integer "id" >= 2^30
// (see the id rule above), "method", optional "params" and optional
// "sessionId". Its reply comes back as CMUX_SHIM_DEVTOOLS_EVENT. Returns 1
// when sent, 0 when the browser is gone, -1 when refused (not a JSON object,
// "id" missing, not an integer or below 2^30, or Chromium refused it).
CMUX_SHIM_EXPORT int cmux_shim_devtools_send(int browser_id, const char* message_json);

// DevTools. DevTools browsers are never tabs: they have their own
// client and report only CMUX_SHIM_DEVTOOLS_* events.
// Key downs in a DevTools browser; browser_id is the inspected page.
CMUX_SHIM_EXPORT void cmux_shim_devtools_set_key_handler(cmux_shim_key_fn key);
// Where the next DevTools of browser_id goes: a child of parent_view
// (NSView*, width x height), or, with parent_view NULL, its own window at
// (x, y, width, height) in screen coordinates (0 size = Chromium's default).
CMUX_SHIM_EXPORT void cmux_shim_devtools_set_placement(int browser_id, void* parent_view, int x, int y, int width, int height);
// The background (ARGB) the next DevTools of browser_id starts with, before
// its frontend draws: the theme color of the pane it docks in. 0 = the
// process default (cmux_shim_set_background_color).
CMUX_SHIM_EXPORT void cmux_shim_devtools_set_background(int browser_id, unsigned int argb);
// cmux_shim_devtools_command_t; returns 0 when browser_id is gone.
CMUX_SHIM_EXPORT int cmux_shim_devtools_command(int browser_id, int command, int x, int y);
// Writes the host's dock side (0 undocked, 1 left, 2 bottom, 3 right) into
// browser_id's DevTools frontend setting, which the frontend applies when it
// loads. Returns 1 when set (or already so), 0 when it cannot be set, -1 when
// Chromium refused it.
CMUX_SHIM_EXPORT int cmux_shim_devtools_set_frontend_dock_side(int browser_id, int side);
// The DevTools browser id of browser_id, or 0 when DevTools is closed.
CMUX_SHIM_EXPORT int cmux_shim_devtools_browser(int browser_id);
CMUX_SHIM_EXPORT void cmux_shim_devtools_set_focus(int browser_id, int focus);
// Shows browser_id's DevTools on one panel or drawer view of its frontend
// ("network", "timeline", "heap-profiler", "rendering"; letters, digits
// and '-' only): opens DevTools when closed and selects the panel once its
// frontend has loaded (DevToolsAPI.showPanel). Returns 0 when browser_id is
// gone or panel is not a valid id.
CMUX_SHIM_EXPORT int cmux_shim_devtools_show_panel(int browser_id, const char* panel);

// Extension actions (fork API v1). Returned strings are freed with
// cmux_shim_free.
CMUX_SHIM_EXPORT char* cmux_shim_ext_actions(int browser_id, int icon_px);
CMUX_SHIM_EXPORT int cmux_shim_ext_action_run(int browser_id, const char* extension_id, int x, int width);
CMUX_SHIM_EXPORT void cmux_shim_ext_action_hide_popup(int browser_id, const char* extension_id);
CMUX_SHIM_EXPORT void cmux_shim_ext_action_context_menu(int browser_id, const char* extension_id, int screen_x, int screen_y);
CMUX_SHIM_EXPORT void cmux_shim_free(char* s);

// Navigation state (fork API v7; NULL/0 on older forks): the tab's history
// with page state as an opaque string (freed with cmux_shim_free), restored
// into a browser created with an empty URL. 1 when the fork has both.
CMUX_SHIM_EXPORT char* cmux_shim_tab_navigation_state(int browser_id);
CMUX_SHIM_EXPORT int cmux_shim_tab_restore_navigation(int browser_id, const char* state);
CMUX_SHIM_EXPORT int cmux_shim_navigation_restore_supported(void);

// Extension management and commands (fork API v3; 0/NULL on older forks).
CMUX_SHIM_EXPORT char* cmux_shim_ext_list(int browser_id);
CMUX_SHIM_EXPORT int cmux_shim_ext_set_enabled(int browser_id, const char* extension_id, int enabled);
CMUX_SHIM_EXPORT int cmux_shim_ext_uninstall(int browser_id, const char* extension_id);
// Fork API v5: reloads an extension (also a terminated one); 0 on older forks.
CMUX_SHIM_EXPORT int cmux_shim_ext_reload(int browser_id, const char* extension_id);
// Fork API v6: moves a pinned extension to `index` among the pinned ones; 0 on older forks.
CMUX_SHIM_EXPORT int cmux_shim_ext_move_pinned(int browser_id, const char* extension_id, int index);
CMUX_SHIM_EXPORT int cmux_shim_ext_set_pinned(int browser_id, const char* extension_id, int pinned);
CMUX_SHIM_EXPORT int cmux_shim_ext_open_options(int browser_id, const char* extension_id);
CMUX_SHIM_EXPORT int cmux_shim_ext_load_unpacked(int browser_id, const char* path);
CMUX_SHIM_EXPORT char* cmux_shim_ext_commands(int browser_id);
CMUX_SHIM_EXPORT int cmux_shim_ext_command_run(int browser_id, const char* extension_id, const char* command);
CMUX_SHIM_EXPORT int cmux_shim_tab_move_to_window(int browser_id, int window_browser_id, int index);
// Answers RENDER_UNRESPONSIVE: terminate = 0 waits (restarts the hang timer),
// 1 ends the renderer (RENDER_TERMINATED follows). Returns 1 when the browser
// had an unanswered hang, 0 otherwise.
CMUX_SHIM_EXPORT int cmux_shim_unresponsive_reply(int browser_id, int terminate);
// Ends a CONTEXT_MENU: command_id < 0 cancels.
CMUX_SHIM_EXPORT void cmux_shim_context_menu_done(int token, int command_id, int event_flags);

// Popup windows extensions create (chrome.windows.create type "popup",
// fork API 11). Enabled, such a window stays hidden and keeps its window id
// until the host attaches it (tab events CMUX_POPUP_WINDOW_CREATED = 10 and
// CMUX_POPUP_WINDOW_BOUNDS = 11 of the fork); disabled (the default), its tab
// moves into a pane window. Call before cmux_shim_initialize; a host that
// enables it must attach or close every such window. No-ops and 0 on older
// forks.
CMUX_SHIM_EXPORT void cmux_shim_set_popup_windows_enabled(int enabled);
// Screen DIPs, top-left origin. Returns 0 when the window is unknown.
CMUX_SHIM_EXPORT int cmux_shim_popup_window_bounds(int window_id, int* x, int* y, int* width, int* height);
// DevTools device mode (fork API 24): the device's screen area the DevTools of
// browser_id (the inspected page) asks for, DIPs from the DevTools view's
// top-left corner. Returns 0 while device mode is off or on an older fork.
CMUX_SHIM_EXPORT int cmux_shim_devtools_inspected_bounds(int browser_id, int* x, int* y, int* width, int* height);
// Attaches the kept window over parent_view (NSView*); 1 on success. Call on a
// later run loop turn than its event.
CMUX_SHIM_EXPORT int cmux_shim_popup_window_attach(int window_id, void* parent_view, int width, int height);

// Side panel header (fork API 13). The side panel stays Chromium's; the
// host draws its header over Chromium's header area. The fork's tab event
// CMUX_SIDE_PANEL_CHANGED = 12 reports changes. State JSON (cef_cmux.h,
// cmux_side_panel_state), freed with cmux_shim_free; NULL on older forks.
CMUX_SHIM_EXPORT char* cmux_shim_side_panel_state(int browser_id);
// control: "close", "pin", "open_in_new_tab", "more_info". Runs Chromium's
// own control; 0 when it is not shown.
CMUX_SHIM_EXPORT int cmux_shim_side_panel_press(int browser_id, const char* control);

// Extension install and permission prompts (fork API 12). result: 0 abort,
// 1 accept, 2 cancel, 3 accept withholding host permissions. Returns 0 when
// the prompt is unknown.
CMUX_SHIM_EXPORT int cmux_shim_install_prompt_reply(int prompt_id, int result);

// chrome.omnibox keyword sessions (fork API 12). Keywords of the tab's
// profile as JSON [{"extension_id","keyword","name","icon_png",
// "default_description"}], freed with cmux_shim_free; NULL on older forks.
CMUX_SHIM_EXPORT char* cmux_shim_omnibox_keywords(int browser_id);
// event: 0 started, 1 changed (value = request id), 2 entered (value =
// 0 current tab, 1 new foreground tab, 2 new background tab), 3 cancelled,
// 4 delete suggestion (text = its content). CHANGED returns 1 when the
// extension listens (OMNIBOX_SUGGESTIONS follows).
CMUX_SHIM_EXPORT int cmux_shim_omnibox_input(int browser_id, const char* extension_id, int event,
                                             const char* text, int value);

// Omnibox preloading (fork API 45; every call is -1 or nothing on older
// forks). Chrome's ladder for the omnibar, with the profile's predictor
// database and Chromium's limits: text_changed registers the matches (the
// default match, what Enter loads, first; types as cmux_omnibox_match_type_t:
// 0 URL typed, 1 history, 2 bookmark, 3 open tab, 4 search typed, 5 search
// suggestion, 6 search history) and prerenders (0) or preconnects (1) the
// default match by its confidence, else 2; confidence gets 0..1. opened ends
// the edit: the URL loaded (NULL for a revert), learn = 0 forgets the matches
// unlearned (popup closed, paste and go); 0 while the database loads.
// UI thread only.
CMUX_SHIM_EXPORT int cmux_shim_omnibox_preload_text_changed(int browser_id, const char* text,
                                                            const char* const* urls, const int* types,
                                                            int count, double* confidence);
CMUX_SHIM_EXPORT int cmux_shim_omnibox_preload_opened(int browser_id, const char* opened_url, int learn);
// Omnibox prerender on (1) or off (0, Chromium-in-CEF's default) for every tab.
CMUX_SHIM_EXPORT void cmux_shim_set_omnibox_prerender(int enabled);

// Chromium never shows a window of its own (fork API 8). The handler
// chooses where each window request goes; without one the fork uses the
// requesting tab's window. No-op on older forks.
CMUX_SHIM_EXPORT void cmux_shim_set_window_request_handler(cmux_shim_window_request_fn handler);
// Browsers (windows) Chromium created outside cmux and never showed since
// start (fork API 8); -1 on older forks.
CMUX_SHIM_EXPORT int cmux_shim_foreign_browser_count(void);

// Downloads (CefBrowserHost::StartDownload, CefDownloadHandler). Starts a
// download of url with browser_id's request context; DOWNLOAD_STARTED
// follows. Only http, https, data and blob URLs (never file:). Returns 0 when
// the browser is gone or the scheme is refused.
CMUX_SHIM_EXPORT int cmux_shim_download_url(int browser_id, const char* url);
// Answers DOWNLOAD_STARTED (download_id = its token): the download goes to
// path (no Chromium dialog); NULL or "" cancels it. Returns 0 when the
// download is not waiting.
CMUX_SHIM_EXPORT int cmux_shim_download_continue(int download_id, const char* path);
// command: 0 cancel, 1 pause, 2 resume (CefDownloadItemCallback). A cancel
// before the download's first update is held and applied then. Returns 0
// when the download is unknown or has finished, or for pause/resume before
// its first update.
CMUX_SHIM_EXPORT int cmux_shim_download_control(int download_id, int command);
// Answers PERMISSION_PROMPT (prompt_token = its token): result 1 allows,
// 2 denies (Chromium remembers both for the origin, except an Allow of
// location, camera or microphone with cmux_shim_capture_use_helper_location,
// applied once); any other value drops
// it unanswered (no dismissal is recorded; Chromium ends it with the page).
// Returns 0 when the prompt is not waiting.
CMUX_SHIM_EXPORT int cmux_shim_permission_continue(int prompt_token, int result);
// Page capture in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md;
// CEFShim/src/shim_capture.mm). 1 when the engine takes captures from the host (the fork's external
// capture API, fork version >= 42); without it every call below does nothing and screen sharing
// stays in cmux. From cmux_shim_shutdown on, every call below does nothing too.
CMUX_SHIM_EXPORT int cmux_shim_capture_supported(void);
// The worker's lines, on the CEF UI (main) thread: each JSON line it sends ({"ready":..},
// {"permissions":..}, {"sources":..}, {"error":..}, {"ended":..}, ...;
// cmux-tui/crates/cmux-rd-host/src/browser_capture.rs), {"gone":{}} once its channel closed (it
// exited, or refused this process), and last a NULL line: the shim is done with `context` (the
// worker was replaced, or the shim shut down) and never passes it again.
typedef void (*cmux_shim_capture_line_fn)(void* context, const char* line);
// Makes the channel and frame port of a new worker, whose lines go to on_line(context, ...), and
// returns the descriptor the host starts `cmux-screen-sharing __browser-capture` with, as its stdin
// and stdout. A previous worker's captures end, its channel closes and its context gets its NULL
// line. -1 on failure: the shim keeps nothing and never calls on_line.
CMUX_SHIM_EXPORT int cmux_shim_capture_prepare(cmux_shim_capture_line_fn on_line, void* context);
// The host started the worker as `pid` on that descriptor: the shim closes its own copy, says hello
// and reads the worker. Returns 0 when nothing was prepared.
CMUX_SHIM_EXPORT int cmux_shim_capture_attach(int pid);
// Asks the worker: what 1 its grants, 2 macOS's Screen Recording prompt for the helper (then its
// grants), 3 its displays and windows (request = the answer's id). The answer is a line.
CMUX_SHIM_EXPORT int cmux_shim_capture_ask(int what, int request);
// Answers a screen-share PERMISSION_PROMPT (prompt_token) with the person's pick: source is a
// "display:<id>" or "window:<id>" the worker listed, label the name the page's track gets (UTF-8,
// cut to 256 bytes at a character boundary, the engine's limit). Mints
// that capture's single-use consent (60 s), registers it with the engine and grants the request
// (video only). Returns 0, leaving the request waiting, when the prompt is not waiting, the source
// is not one of those forms, no worker is attached or the engine refused the source.
CMUX_SHIM_EXPORT int cmux_shim_display_capture_allow(int prompt_token, const char* source, const char* label);
// Stops the screen captures of browser_id: for the host's Stop control, which is not built yet (no caller; the
// capture indicator and Stop are plans/cmux-next/browser-permissions-shared-helper.md §9).
CMUX_SHIM_EXPORT void cmux_shim_browser_stop_capture(int browser_id);
// Before cmux_shim_initialize: pages' location comes from the helper's worker instead of Chromium's
// CoreLocation in cmux's process (CEFShim/src/shim_location.mm; fork API 42; a host whose build has the
// helper). Chromium's own location source is never made; every Allow of a page's location, camera or
// microphone is applied once (the fork's cmux-capture-grants-once switch), so each use passes the
// host's decision. When cmux_shim_permission_continue allows a page's location, the shim opens that
// tab's location session in the running worker with a single-use consent first (the host starts the
// worker before it allows; with none, the page's position is unavailable); the session ends when the
// tab closes. The worker's location lines
// ({"location":..}, {"position":..}, {"location_error":..}, {"location_refused":..}) reach the
// engine and the host's line callback. Returns 1 when it will, 0 with a shim or engine without it.
CMUX_SHIM_EXPORT int cmux_shim_capture_use_helper_location(void);
// Answers AUTH_PROMPT (token): a non-NULL user continues with user and password;
// NULL cancels (the server's 401 page loads). Returns 0 when it is not waiting.
CMUX_SHIM_EXPORT int cmux_shim_auth_continue(int token, const char* user, const char* password);

// Shutdown ordering (fork API v2).
CMUX_SHIM_EXPORT void cmux_shim_close_all(void);
CMUX_SHIM_EXPORT int cmux_shim_live_browser_count(void);
CMUX_SHIM_EXPORT int cmux_shim_window_count(void);  // -1 when the fork API is missing
CMUX_SHIM_EXPORT void cmux_shim_shutdown(void);
// Quit, before cmux_shim_shutdown: commits every request context's cookie
// store to disk (CefCookieManager::FlushStore), so CefShutdown has no cookie
// write left and a quit its deadline ends inside CefShutdown keeps them. REPLY
// with `reply` and browser 0 follows once every store answered (at once when
// there is none): a = stores flushed. Returns 1 when started.
CMUX_SHIM_EXPORT int cmux_shim_flush_cookie_stores(int reply);

// Site state for Page Info (ABI 3). Content types are named as
// SitePermissionKind raw values ("location", "popups", "thirdPartySignIn",
// see shim_site.mm); values are cef_content_setting_values_t.
//
// The effective setting for url in the browser's request context; url NULL
// or "" returns the default for the type. -1 for an unknown type or browser.
CMUX_SHIM_EXPORT int cmux_shim_content_setting(int browser_id, const char* url, const char* type);
// Stores value for url (0 = CEF_CONTENT_SETTING_VALUE_DEFAULT clears it);
// url "" sets the profile default (not for an incognito context). Returns 1
// when handed to CEF.
CMUX_SHIM_EXPORT int cmux_shim_set_content_setting(int browser_id, const char* url, const char* type, int value);
// Visits every cookie of the browser's request context. REPLY with `reply`
// follows, s1 = [{"name","domain","path"}]. Returns 0 when not started.
CMUX_SHIM_EXPORT int cmux_shim_visit_cookies(int browser_id, int reply);
// Deletes the host and domain cookies of url named name (every name when
// name is NULL or ""). REPLY with `reply` follows, a = deleted count.
CMUX_SHIM_EXPORT int cmux_shim_delete_cookies(int browser_id, int reply, const char* url, const char* name);
// Downloads the favicon at url through the browser's own request context
// (CefBrowserHost::DownloadImage as a favicon: the tab's cookies and
// profile), at most max_size pixels square. REPLY with `reply` follows:
// a = HTTP status (0 when the fetch failed), s1 = base64 PNG at 1x, or "".
// Returns 0 when the browser is gone, url is empty or max_size <= 0.
CMUX_SHIM_EXPORT int cmux_shim_download_favicon(int browser_id, int reply, const char* url, int max_size);
// GETs an https url through the browser's request context with that
// profile's stored cookies, first party for url itself, never following a
// redirect, never answering an auth prompt, bypassing the cache (email
// verification AutoFill reads Gmail's inbox feed with it). The body never
// reaches a page. REPLY with `reply` follows: a = HTTP status (0 on failure
// or a body over max_bytes), s1 = base64 body. Returns 0 when the browser is
// gone, url is not https or max_bytes <= 0.
CMUX_SHIM_EXPORT int cmux_shim_profile_fetch(int browser_id, int reply, const char* url, int max_bytes);
// Browser import: writes cookies into the request context of
// profile_cache_path (a persistent profile; an off-the-record key returns 0),
// creating the context when no tab opened it yet. json = [{"url","name",
// "value","domain","path","secure","httponly","same_site" (cef_cookie_same_site_t),
// "has_expires","expires","creation","last_access" (decimal strings,
// microseconds since 1601), plus optional CHIPS fields
// "partition_top_level_site" (string) and "has_cross_site_ancestor" (bool)
// stored via fork API 44 cmux_set_partitioned_cookie (rejected fail-closed
// when API 44 is absent so CHIPS cookies are never unpartitioned)}]. REPLY with
// `reply` and browser 0 follows once every cookie was handled: a = written,
// s1 = {"written","rejected"}.
// Returns 0 when nothing was started (bad path or JSON).
CMUX_SHIM_EXPORT int cmux_shim_import_cookies(const char* profile_cache_path, int reply, const char* json);
// Clear Browsing Data: deletes the cookies of profile_cache_path (a
// persistent profile; an off-the-record key returns 0) created at or after
// `since` (microseconds since 1601; 0 deletes every cookie), creating the
// context when no tab opened it yet. REPLY with `reply` and browser 0
// follows: a = cookies deleted. Returns 0 when nothing was started.
CMUX_SHIM_EXPORT int cmux_shim_clear_cookies(const char* profile_cache_path, int reply, int64_t since);
// Browser import: saved passwords into the Chromium password store of
// profile_cache_path (a persistent profile; an off-the-record key returns 0),
// the store autofill reads, encrypted with cmux's own Keychain key. Every
// field is UTF-8 with an explicit length (no terminator needed). The shim
// copies the entries before it returns, so the caller zeroes its buffers at
// once; the shim zeroes its copies when the store has taken them. Values are
// never logged. REPLY with `reply` and browser 0 follows: s1 = {"added",
// "duplicate","conflict","rejected"} (counts), plus "conflicts" (the indices
// of the conflicting entries) on API 20. Returns 0 when nothing was started
// (bad path, or the fork lacks cmux_password_import: API 15).
typedef struct {
  const char* url;
  size_t url_length;
  const char* signon_realm;
  size_t signon_realm_length;
  const char* username;
  size_t username_length;
  const char* password;
  size_t password_length;
  // Microseconds since 1601 (Chromium time); 0 = now.
  int64_t created;
} cmux_shim_password_entry;
CMUX_SHIM_EXPORT int cmux_shim_import_passwords(const char* profile_cache_path, int reply, const cmux_shim_password_entry* entries,
                                                int count);
// sizeof(cmux_shim_password_entry): Swift writes entries at the C offsets
// (url 0, url_length 8, signon_realm 16, signon_realm_length 24, username 32,
// username_length 40, password 48, password_length 56, created 64) and
// refuses to call when this is not 72.
CMUX_SHIM_EXPORT int cmux_shim_password_entry_size(void);
// 1 when this fork can write passwords (cmux_password_import, API 15).
CMUX_SHIM_EXPORT int cmux_shim_password_import_available(void);
// Answers a PASSWORD_PROMPT: action 0 save, 1 update, 2 never for the site,
// 3 dismiss (cmux_password_prompt_action_t). `username` NULL keeps the
// submitted one. Returns 0 for a gone or answered prompt, or a fork without
// the prompt handler (API 20).
CMUX_SHIM_EXPORT int cmux_shim_password_prompt_answer(int prompt_id, int action, const char* username);
// Chromium suggests generated passwords without a Google account (fork API
// 20; Chromium's default needs sync). Still only where saving and filling
// are on. Returns 0 when the fork lacks it. UI thread.
CMUX_SHIM_EXPORT int cmux_shim_set_password_generation_enabled(int enabled);
// 1 when an import reply lists the conflicting rows ("conflicts": indices
// into the entries) and those can be replaced (API 20).
CMUX_SHIM_EXPORT int cmux_shim_password_replace_available(void);
// Saves each entry's password over the saved one for its sign-in, the
// person's explicit choice for a conflict; never adds a sign-in. Replies
// {"updated","missing","rejected"} like cmux_shim_import_passwords does.
CMUX_SHIM_EXPORT int cmux_shim_replace_passwords(const char* profile_cache_path, int reply,
                                                 const cmux_shim_password_entry* entries, int count);
// Turns Chromium's password filling on or off in one tab. An agent-driven
// tab has it off: a page script could otherwise read a filled password
// after an automated click (plans/cmux-next/browser.md, "Secure sign-in").
// Returns 0 when the fork lacks cmux_tab_set_password_fill (API 15).
CMUX_SHIM_EXPORT int cmux_shim_set_password_fill(int browser_id, int enabled);
// Refuses (refuse 1) or allows (0) every WebAuthn create and get of one tab
// (fork API 23, cmux_tab_set_webauthn_mode): an agent-driven tab never shows
// a Touch ID sheet, an account chooser or a phone QR code; the page gets
// NotAllowedError. Its popups start in its mode. Returns 0 when the fork
// lacks the call or the tab is gone.
CMUX_SHIM_EXPORT int cmux_shim_tab_set_webauthn_mode(int browser_id, int refuse);
// Records the tab's later visits as an agent's (is_agent 1) or the person's (0)
// (fork API 37, cmux_tab_set_history_actor; RFD 0125 D5): an agent's visits stay
// in history but add no visited link and never count for Most Visited, so a
// link only the agent opened keeps its unvisited color in the person's pages.
// Its popups start marked. Returns 0 when the fork lacks the call or the tab is gone.
CMUX_SHIM_EXPORT int cmux_shim_tab_set_history_actor(int browser_id, int is_agent);
// Profile (Touch ID) passkeys of profile_cache_path (fork API 18,
// cmux_profile_passkeys_list / cmux_profile_passkey_delete; the Passwords
// page, plans/cmux-next/passwords.md 1.4). Metadata only, never key
// material. 1 when this fork has both calls.
CMUX_SHIM_EXPORT int cmux_shim_passkeys_available(void);
// REPLY with `reply` and browser 0 follows once the profile is initialized:
// a = 1 and s1 = the fork's JSON array [{"rp_id","credential_id" (base64url),
// "user_name","user_display_name"}], or a = 0 and s1 empty when the keychain
// could not be read. Returns 0 when nothing was started (bad path, an
// off-the-record key, or the fork lacks the call).
CMUX_SHIM_EXPORT int cmux_shim_passkeys_list(const char* profile_cache_path, int reply);
// Deletes one profile passkey by its credential id (base64url, as listed).
// REPLY with `reply` and browser 0 follows: a = 1 deleted, 0 not. Returns 0
// when nothing was started (as above, or an empty id).
CMUX_SHIM_EXPORT int cmux_shim_passkey_delete(const char* profile_cache_path, const char* credential_id, int reply);
// Password manager core (fork API 18: cmux_password_list, _remove,
// _exception_remove, _set_username, _reveal, _export; the Passwords page,
// plans/cmux-next/passwords.md 1.4). profile_cache_path is a persistent
// profile (an off-the-record key returns 0). Ids are the store's decimal
// primary keys, as listed. Each call returns 0 when nothing was started (bad
// input, or the fork lacks the call); otherwise exactly one REPLY (browser 0,
// request `reply`) follows on the main thread once the profile is
// initialized. Passwords never travel in a REPLY, a CEF value or a log line.
// 1 when this fork has all six calls.
CMUX_SHIM_EXPORT int cmux_shim_password_core_available(void);
// REPLY: a = 1 and s1 = the fork's JSON {"passwords":[{"id","site","url",
// "username","created","last_used" (ms since 1970, 0 = never),"times_used",
// "weak","reused"}],"exceptions":[{"id","site"}]} (metadata only), or a = 0.
CMUX_SHIM_EXPORT int cmux_shim_password_list(const char* profile_cache_path, int reply);
// Removes saved sign-ins by id. REPLY: a = removed count, or -1.
CMUX_SHIM_EXPORT int cmux_shim_password_remove(const char* profile_cache_path, const char* const* ids, int count, int reply);
// Removes one never-save site. REPLY: a = 1 removed, 0 not found, -1 failed.
CMUX_SHIM_EXPORT int cmux_shim_password_exception_remove(const char* profile_cache_path, const char* id, int reply);
// Changes one sign-in's username (UTF-8, may be empty). REPLY: a = 1 changed
// (or equal), 0 not found, -2 another sign-in of the site has it, -1 failed.
CMUX_SHIM_EXPORT int cmux_shim_password_set_username(const char* profile_cache_path, const char* id, const char* username,
                                                     int reply);
// One password for the native reveal sheet or the pasteboard, after the app
// authenticated the device owner. NOT a REPLY: `done` runs exactly once on
// the main thread with the UTF-8 bytes (not terminated) in a shim buffer that
// is valid only during the call and zeroed after it; NULL and 0 when the id
// is not found or the store failed. The app copies the bytes into SecretBytes
// inside `done`. Returns 0 (and never calls `done`) when nothing was started.
typedef void (*cmux_shim_password_reveal_fn)(void* ctx, const char* password, size_t length);
CMUX_SHIM_EXPORT int cmux_shim_password_reveal(const char* profile_cache_path, const char* id,
                                               cmux_shim_password_reveal_fn done, void* ctx);
// Writes every saved sign-in as Chrome's password CSV to the absolute
// file_path (the fork writes a 0600 temp file and renames it; a symlink is
// replaced, never followed). REPLY: a = sign-ins written, or -1.
CMUX_SHIM_EXPORT int cmux_shim_password_export(const char* profile_cache_path, const char* file_path, int reply);
// The visible entry's SSL status as JSON {"secure","certStatus",
// "contentStatus","sslVersion","url","chain":[base64 DER, leaf first]}, or
// NULL. Free with cmux_shim_free_owned.
CMUX_SHIM_EXPORT char* cmux_shim_ssl_status(int browser_id);
// Turns certificate warnings on again (Page Info "Turn on warnings"): clears
// every certificate error decision the user made in the browser's request
// context (CefRequestContext::ClearCertificateExceptions; CEF has no
// per-host call), then closes the context's connections (CloseAllConnections,
// as Chrome does) so the next load verifies the server again. REPLY with
// `reply` follows once both finished, a = 1. Returns 0 when not started.
CMUX_SHIM_EXPORT int cmux_shim_clear_certificate_exceptions(int browser_id, int reply);
// Proceed on the host's certificate warning page. Chromium fails a main-frame
// load with a certificate error (the host shows its warning) unless this was
// called for the browser, `host` and error `code` first: that error then
// continues (Chromium remembers it for the profile), or, with
// `chromium_decides`, goes to Chromium's own interstitial, which knows
// whether HSTS allows proceeding. Returns 0 when the browser is gone.
CMUX_SHIM_EXPORT int cmux_shim_certificate_proceed(int browser_id, const char* host, int code, int chromium_decides);
CMUX_SHIM_EXPORT void cmux_shim_free_owned(char* s);

// Renderer processes of a tab (resource hover cards). Writes at most
// `capacity` distinct renderer client ids (Chromium's RenderProcessHost id,
// the `--renderer-client-id=` switch of that renderer's helper process)
// that host a frame of browser_id: the main frame and every out-of-process
// iframe. Returns how many it wrote; 0 when the browser is gone.
CMUX_SHIM_EXPORT int cmux_shim_renderer_client_ids(int browser_id, int* out, int capacity);
// Remote localhost (plans/cmux-next/remote-localhost.md). Call before the
// first window with profile_cache_path each launch: that request context
// sends every request (loopback included) to the app's proxy at
// 127.0.0.1:port, which accepts only this app's processes. Returns 1 when
// stored.
CMUX_SHIM_EXPORT int cmux_shim_set_context_proxy(const char* profile_cache_path, int port);
// A browser profile's own proxy (#24432): profile_cache_path's request
// context uses exactly `server` ("http|https|socks5://host:port", one server,
// no credentials), bypassing the hosts of bypass_list (";"-separated, may be
// empty), with WebRTC UDP kept inside the proxy. A dead proxy fails closed:
// Chromium never falls back to direct. An empty server clears it (system
// proxy settings again). Applies to a context made earlier this launch now
// and to a later one when it initializes. Returns 1 when stored, 0 for an
// invalid server or a remote machine's context.
CMUX_SHIM_EXPORT int cmux_shim_set_context_proxy_server(const char* profile_cache_path, const char* server, const char* bypass_list);
// 2 applied to the request context, 1 pending (not initialized yet),
// 0 none, -1 Chromium refused the preference.
CMUX_SHIM_EXPORT int cmux_shim_context_proxy_state(const char* profile_cache_path);
// Drops the shim's request context for profile_cache_path. A key that starts
// with "cmux-otr:" names an off-the-record context (an empty cache path: a
// unique in-memory profile); Chromium destroys that profile, with all of its
// data, once no browser uses it.
CMUX_SHIM_EXPORT void cmux_shim_release_context(const char* profile_cache_path);
// Main-frame navigation guard of browser_id. mode is a bit set.
// Bits 0-1, the store (http(s) only): 0 unrestricted, 1 must stay loopback
// (a remote machine's store), 2 must not be loopback (a normal store in a
// remote workspace). A violation is cancelled and reported as
// NAVIGATION_REROUTE.
// Bit 2 (4), agent-driven tab: a main-frame navigation (redirects and
// history steps included) to a Chromium page is cancelled before commit,
// with no event; the tab stays on its page. Chromium pages: the schemes
// chrome, chrome-extension, chrome-untrusted, chrome-search, devtools,
// chrome-devtools and view-source; about: other than blank and srcdoc;
// blob: and filesystem: of those. The same rule as AgentURLPolicy.swift
// (plans/cmux-next/passwords.md, section 2).
CMUX_SHIM_EXPORT void cmux_shim_set_navigation_guard(int browser_id, int mode);
// The callback of a sign-in session (ASWebAuthenticationSession) that runs in
// browser_id: a custom scheme, or an https host and path (auth_callback_policy.h).
// A main-frame navigation (redirects included) to it is cancelled before it
// loads and reported as AUTH_CALLBACK. All empty or NULL clears it.
CMUX_SHIM_EXPORT void cmux_shim_set_auth_callback(int browser_id, const char* scheme, const char* https_host,
                                                  const char* https_path);

// Profile preferences (UI thread). Only these names are allowed:
// credentials_enable_service, credentials_enable_autosignin,
// autofill.profile_enabled, autofill.credit_card_enabled,
// password_manager.biometric_authentication_filling. A profile is known
// once its request context initialized this launch (a tab of that profile
// opened, or a cookie import created it); cmux_shim_release_context forgets
// it and its watches.
//
// JSON {"value": true|false|null, "modifiable": true|false} (value null when
// the preference is missing or not a boolean), freed with
// cmux_shim_free_owned; NULL for an unknown profile or a name not allowed.
CMUX_SHIM_EXPORT char* cmux_shim_pref_get(const char* profile_cache_path, const char* pref_name);
// 1 set; 0 not modifiable or name not allowed; -1 refused (unknown profile,
// or Chromium failed to set it).
CMUX_SHIM_EXPORT int cmux_shim_pref_set_bool(const char* profile_cache_path, const char* pref_name, int value);
// enabled != 0: CMUX_SHIM_PREF_CHANGED for every change of pref_name in the
// profile; 0 stops it. Returns 1 when done (also for a repeat), 0 for an
// unknown profile (enable only), a name not allowed, or a failed
// registration. Shutdown releases every watch.
CMUX_SHIM_EXPORT int cmux_shim_pref_watch(const char* profile_cache_path, const char* pref_name, int enabled);

// The chrome.bookmarks bridge (fork API 22, cmux_bookmarks_sync): makes
// Chromium's Bookmarks bar and Other bookmarks of the profile equal to
// tree_json ({"nodes": [...]}, pre-order). 1 applied; 0 the model is not
// loaded yet (CMUX_SHIM_BOOKMARKS_EVENT "loaded" follows); -1 refused, also
// when the engine has no bridge.
CMUX_SHIM_EXPORT int cmux_shim_bookmarks_sync(const char* profile_cache_path, const char* tree_json);

// cmux-page:// pages served from a folder. The scheme
// is registered at startup in every process (standard, secure,
// CORS-enabled, fetch-enabled). This call serves cmux-page://<id>/ from
// resource_root for every profile, also profiles opened later; a repeat
// replaces the folder and policy of that id. id is lowercased and must be
// [a-z0-9.-] (for example cmux.settings, cmux.history, cmux.apps,
// cmux.agent); the page origin is cmux-page://<id>. Reserved ids ("cmux"
// and every "cmux." id, PageID.isReserved in CmuxNextPages) are refused
// here: only cmux_shim_page_scheme_add_first_party serves them. Responses: GET only
// (else 405); the URL path resolves below resource_root (real paths,
// compared component-wise; ".." and symlink escapes are 404); "/" serves
// index.html; only .html .js .mjs .css .json .svg .wasm .woff .woff2 .ttf
// .otf, anything else 404. Every response has Content-Security-Policy = csp
// (NULL = "default-src 'self'") and X-Content-Type-Options: nosniff.
// Returns 1 when added, 0 for a bad or reserved id or a root that is not a
// directory.
CMUX_SHIM_EXPORT int cmux_shim_page_scheme_add(const char* id, const char* resource_root, const char* csp);
// The same for a reserved id only (0 for any other id): the app's
// first-party registration, which passes the page's bundled resource root
// after checking it against the first-party table (FirstPartyPageSchemes).
CMUX_SHIM_EXPORT int cmux_shim_page_scheme_add_first_party(const char* id, const char* resource_root, const char* csp);
// The same, and the page host answers every path whose first component
// (percent-decoded) is one of dynamic_prefixes (newline-separated, e.g.
// "__patch\nasset"); the folder never serves such a path. A request from a
// page in a browser emits CMUX_SHIM_PAGE_RESOURCE; any other is a 404.
// entry is the file "/" serves (NULL or empty = index.html; a plain file
// name, as diff-page.html for pages that share one build folder).
CMUX_SHIM_EXPORT int cmux_shim_page_scheme_add_first_party_dynamic(const char* id, const char* resource_root,
                                                                   const char* csp, const char* dynamic_prefixes,
                                                                   const char* entry);
// The page host's answer to CMUX_SHIM_PAGE_RESOURCE `token`: status (200,
// 404), mime (NULL = application/octet-stream) and length bytes of body,
// copied. The page's CSP and the other page headers are added. Any thread.
// Returns 1 when the request was waiting, 0 when it ended or was answered.
CMUX_SHIM_EXPORT int cmux_shim_page_resource_respond(int token, int status, const char* mime, const void* body,
                                                     size_t length);
// The same for a byte range of a video or audio file: status (200, 206, 416,
// 404) and range_headers, newline-separated `Name: value` lines of which only
// Content-Range and Accept-Ranges are kept (NULL = none).
CMUX_SHIM_EXPORT int cmux_shim_page_resource_respond_ranged(int token, int status, const char* mime,
                                                            const char* range_headers, const void* body,
                                                            size_t length);

// The same with the page's CSP for this answer (NULL or empty = the page's own; a value with a CR or
// LF is dropped). The live web loop sends a dev server's policy with each file it serves.
CMUX_SHIM_EXPORT int cmux_shim_page_resource_respond_page(int token, int status, const char* mime,
                                                          const char* range_headers, const char* csp,
                                                          const void* body, size_t length);
// While live is 1, every request of a first-party cmux-page:// page reaches the page host as
// CMUX_SHIM_PAGE_RESOURCE, as a dynamic path does, instead of being read from the page's folder
// (the live web loop, web-dev.json). Any thread; applies to the next request.
CMUX_SHIM_EXPORT void cmux_shim_page_scheme_set_live(int live);
// The browser whose agent chat (cmux-page://cmux.agent/) top document is answered with
// `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: credentialless` (cross-
// origin isolated), which puts that document in the chat site's one isolated renderer instead of the renderer every other chat shares
// (OwnRendererHeaders, cmux_page_path.h). 0 for none. Main thread; applies to the next load.
CMUX_SHIM_EXPORT void cmux_shim_page_own_renderer(int browser_id);

// WebAuthn ceremonies in the embedder (fork API 45:
// cmux_set_webauthn_delegate, cmux_webauthn_complete; CEFShim/src/shim_webauthn.mm).
// A page nobody sees, or a tab in CMUX_WEBAUTHN_MODE_DELEGATE, sends its
// navigator.credentials.create / get here instead of NotAllowedError.
// `request_json` (valid only during the call; main thread) is one object:
// {"request_id","browser_id","type" (0 create, 1 get),"mediation" (0 modal,
// 1 conditional, 2 immediate, 3 ambient),"origin","top_origin","cross_origin",
// "rp_id","options_json" (the WebAuthn options as JSON text),"user_activation",
// "tab_mode","detached","main_frame"}.
typedef void (*cmux_shim_webauthn_request_fn)(void* ctx, const char* request_json);
// Chromium ended request `request_id` without the host's answer: reason 0
// the page aborted or timed out, 1 its document is gone. Main thread.
typedef void (*cmux_shim_webauthn_cancel_fn)(void* ctx, int request_id, int reason);
// Sets the delegate (on_request NULL removes it; conditional mediation stays
// refused). Ends every pending request with NotAllowedError. Returns 1 when
// set, 0 when the fork lacks the calls (found by symbol, not by API number)
// or refused it. UI thread, after CefInitialize.
CMUX_SHIM_EXPORT int cmux_shim_webauthn_set_delegate(cmux_shim_webauthn_request_fn on_request,
                                                     cmux_shim_webauthn_cancel_fn on_cancel, void* ctx,
                                                     int platform_authenticator);
// Answers a request once: the credential as PublicKeyCredential.toJSON()
// JSON, or `error_name` (a DOMException name) and `error_message`. Returns
// the fork's result: 1 answered, -1 the credential failed the fork's checks
// (the page got NotAllowedError), 0 unknown or ended request, or no fork call.
CMUX_SHIM_EXPORT int cmux_shim_webauthn_complete(int request_id, const char* response_json, const char* error_name,
                                                 const char* error_message);
// Sends every WebAuthn request of tab `browser_id` to the delegate, also while
// the page shows (CMUX_WEBAUTHN_MODE_DELEGATE: the person answers in cmux's
// prompt, which can ask their iPhone). Returns 1 when set; 0 when no delegate is set (the tab keeps
// its mode), the fork lacks the mode, or the tab is unknown. UI thread.
CMUX_SHIM_EXPORT int cmux_shim_webauthn_delegate_tab(int browser_id);

#ifdef __cplusplus
}
#endif

#endif  // CMUX_CEF_SHIM_H_
