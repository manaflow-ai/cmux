// C ABI between the remote browser host (Rust) and its CEF shim (C++).
// plans/cmux-next/remote-tab-r2.md section 1. The shim owns every CEF type;
// Rust sees plain C values. All callbacks run on the CEF UI thread (the
// process main thread); every rb_shim_* call except rb_shim_post must be made
// on that thread (Rust posts work there with rb_shim_post).
#ifndef CMUX_RB_SHIM_H_
#define CMUX_RB_SHIM_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The layout of cef_cmux.h's cmux_rp_frame_t (API 19).
typedef struct {
  int64_t lease;
  int coded_width;
  int coded_height;
  int visible_x;
  int visible_y;
  int visible_width;
  int visible_height;
  int has_update_rect;
  int update_x;
  int update_y;
  int update_width;
  int update_height;
  int has_capture_counter;
  int64_t capture_counter;
  int64_t timestamp_us;
  void* io_surface;
  const void* pixels;
  int stride;
} rb_frame_t;

typedef struct {
  void* context;
  // CEF is initialized; tabs may open.
  void (*on_ready)(void* context);
  // rb_shim_open_tab(request) created browser `browser_id`.
  void (*on_tab_created)(void* context, int request, int browser_id);
  void (*on_tab_closed)(void* context, int browser_id);
  void (*on_title)(void* context, int browser_id, const char* title_utf8);
  void (*on_url)(void* context, int browser_id, const char* url_utf8);
  // A captured frame; hand it back with rb_shim_frame_release(lease).
  void (*on_frame)(void* context, int browser_id, const rb_frame_t* frame);
  // A key the page did not handle (send it back to the viewer).
  void (*on_key_unhandled)(void* context, int browser_id, const char* code,
                           int modifiers);
  // A page context menu (token answered with rb_shim_context_menu_result) or
  // a <select> popup (answered with rb_shim_popup_menu_result).
  // `items_json` is the menu model (remote-tab-protocol.md MenuItem list).
  void (*on_context_menu)(void* context, int browser_id, int64_t token, int x,
                          int y, const char* items_json);
  void (*on_popup_menu)(void* context, int browser_id, int64_t token, int x,
                        int y, int width, int height, const char* items_json,
                        int selected, int multiple);
  // Viz needs begin frames for this browser (RP3) or not.
  void (*on_needs_begin_frames)(void* context, int browser_id, int needs);
  // A JS dialog (token answered with rb_shim_dialog_result). `kind` is
  // "alert", "confirm", "prompt" or "beforeunload"; `default_text` is NULL
  // except for a prompt.
  void (*on_dialog)(void* context, int browser_id, int64_t token,
                    const char* kind, const char* origin_utf8,
                    const char* message_utf8, const char* default_text_utf8,
                    int is_reload);
  // Chromium reset this browser's dialog state (navigation, close): its
  // pending dialog callbacks are gone; the host cancels them on the viewers.
  void (*on_dialog_reset)(void* context, int browser_id);
  // A popup surface (RP7; date and color pickers, autofill and datalist
  // suggestions, extension popups): opened or moved (visible 1, rect in the
  // page's DIP) or gone (visible 0). `kind` is cef_cmux.h's CMUX_RP_SURFACE_*
  // (1 page popup; API 21: 2 autofill, 3 extension popup, 4 bubble).
  void (*on_surface)(void* context, int browser_id, int surface_id, int kind,
                     int visible, int x, int y, int width, int height);
  // A captured frame of a surface (rb_shim_surface_capture); hand it back
  // with rb_shim_frame_release(lease).
  void (*on_surface_frame)(void* context, int surface_id,
                           const rb_frame_t* frame);
  // The page started or stopped loading; history can go back or forward.
  void (*on_loading_state)(void* context, int browser_id, int loading,
                           int can_go_back, int can_go_forward);
  // The page's cursor changed (`cef_cursor_type_t`).
  void (*on_cursor)(void* context, int browser_id, int cursor_type);
  // The page asked for a new tab or window (a popup, or a link Chromium opens
  // in a new tab: Cmd-click, the context menu's Open Link in New Tab); the
  // shim cancelled the native one. `disposition` is a
  // `cef_window_open_disposition_t`.
  void (*on_open_tab)(void* context, int browser_id, const char* url_utf8,
                      int disposition, int user_gesture);
  // Whether a file: URL may load (a navigation or a subresource: frame,
  // image, fetch). 1 allows. Called on the UI and IO threads. NULL allows all.
  int (*on_file_load)(void* context, const char* url_utf8);
  // The focused field's text input state (cef_cmux.h cmux_rp_text_input_fn):
  // ui::TextInputType (0 = none), composition rects and the caret, x y w h in
  // DIP (= the page's CSS pixels); `caret` is NULL when there is none.
  void (*on_text_input)(void* context, int browser_id, int input_type,
                        const int* rects, int rect_count, const int* caret);
  // Chromium dropped one pending dialog without an answer: the frame that
  // asked went away (an iframe removed while its alert showed) or the tab
  // closed. The shim answered and forgot its callback; the host cancels it on
  // the viewers. NULL: dialogs end only with on_dialog_reset.
  void (*on_dialog_dropped)(void* context, int browser_id, int64_t token);
  // A find result (rb_shim_find): the match count and the active match
  // (1-based, 0 or less while none is chosen); `final_update` is 1 for the
  // search's last report.
  void (*on_find_result)(void* context, int browser_id, int count,
                         int active, int final_update);
  // The page's background facts changed (a JSON object: the computed
  // background-color of <html> and <body>, whether <html> has a background
  // image, the matching theme-color and whether the page's color scheme is
  // dark; src/page_color.rs resolves them). Read in the page by the browser
  // process over DevTools, at load and when the page changes them, never per
  // frame. NULL: not read.
  void (*on_page_colors)(void* context, int browser_id,
                         const char* facts_json);
} rb_shim_callbacks_t;

// Runs the process: helper processes return their exit code at once; the
// browser process initializes CEF with --cmux-remote-presentation, calls
// on_ready and runs the message loop until rb_shim_quit. `cache_dir` holds the
// profile. Returns the process exit code. rb_shim_quit closes every tab and
// ends the loop when the last one is closed (CefShutdown needs them closed).
int rb_shim_run(int argc, char** argv, const char* cache_dir,
                int external_begin_frames,
                const rb_shim_callbacks_t* callbacks);
void rb_shim_quit(void);

// Runs fn(ctx) on the CEF UI thread (any thread may call this).
void rb_shim_post(void (*fn)(void*), void* ctx);
// Runs fn(ctx) on the CEF UI thread after `delay_ms` (bounded waits of the
// smoke mode; runtime code paces on frame and begin-frame signals).
void rb_shim_post_delayed(void (*fn)(void*), void* ctx, int64_t delay_ms);

// The headless screen (DIP and scale; cmux_rp_set_screen).
int rb_shim_set_screen(int width_dip, int height_dip, double scale);
// Opens a Chrome-style tab in a headless window; on_tab_created reports it.
int rb_shim_open_tab(int request, const char* url, int width_dip,
                     int height_dip);
void rb_shim_close_tab(int browser_id);
// A shared host (one process, many tabs): sets the virtual screen and resizes
// only `browser_id`'s window (-1: none yet).
int rb_shim_set_tab_screen(int browser_id, int width_dip, int height_dip,
                           double scale);
// rb_shim_open_tab in a request context of its own whose cache (cookies,
// storage, HTTP cache) is `cache_dir`, a directory under rb_shim_run's
// cache_dir.
int rb_shim_open_tab_in(int request, const char* url, int width_dip,
                        int height_dip, const char* cache_dir);

int rb_shim_capture(int browser_id, int on, int min_period_us);
int rb_shim_capture_refresh(int browser_id);
void rb_shim_frame_release(int64_t lease);
int rb_shim_begin_frame(int browser_id, int64_t interval_us);

// Input (the values of cmux_remote_browser::rp_input::RpCall).
int rb_shim_send_key(int browser_id, int down, const char* code,
                     const char* key, const char* text,
                     const char* unmodified_text, int modifiers,
                     const char* const* command_names,
                     const char* const* command_values, int command_count);
int rb_shim_send_mouse(int browser_id, int kind, double x, double y,
                       int button, int click_count, int modifiers);
int rb_shim_send_wheel(int browser_id, double x, double y, double dx,
                       double dy, int precise, int phase, int momentum_phase,
                       int modifiers);
int rb_shim_send_pinch(int browser_id, int phase, double scale, double x,
                       double y);
int rb_shim_ime_set_composition(int browser_id, const char* text_utf8,
                                int selection_start, int selection_end,
                                int replace_start, int replace_end);
int rb_shim_ime_commit(int browser_id, const char* text_utf8,
                       int replace_start, int replace_end);
int rb_shim_ime_finish(int browser_id, int keep_selection);
int rb_shim_ime_cancel(int browser_id);

// The viewer's window is active or not (cmux_rp_set_active): page popups
// open only in an active widget.
int rb_shim_set_active(int browser_id, int active);
// Popup surfaces (RP7): capture (frames come to on_surface_frame), mouse
// input in the surface's DIP (kind 0 move, 1 down, 2 up), close.
int rb_shim_surface_capture(int surface_id);
int rb_shim_surface_send_mouse(int surface_id, int kind, double x, double y,
                               int button, int click_count, int modifiers);
int rb_shim_surface_close(int surface_id);
// One full frame of a captured surface now (cmux_rp_surface_refresh, API 21;
// 0 on an older fork or for an unknown surface).
int rb_shim_surface_refresh(int surface_id);

// Menu answers: command id (-1 cancels) / option indices (count < 0 cancels).
int rb_shim_context_menu_result(int64_t token, int command_id);
int rb_shim_popup_menu_result(int64_t token, const int* indices, int count);
// Dialog answer: accept (OK/Leave) or not, with the prompt text (may be NULL).
// Returns 0 when the token is not pending (answered or reset).
int rb_shim_dialog_result(int64_t token, int accept, const char* text_utf8);

// Navigation of the main frame: load a URL, back, forward, reload (bypassing
// the cache when `ignore_cache`), stop. Return 0 for an unknown browser.
int rb_shim_load_url(int browser_id, const char* url_utf8);
int rb_shim_go_back(int browser_id);
int rb_shim_go_forward(int browser_id);
int rb_shim_reload(int browser_id, int ignore_cache);
int rb_shim_stop_load(int browser_id);

// Find in page: a new search (`find_next` 0) or the next / previous match of
// the running one; results come to on_find_result. Stop ends the search and
// clears its highlights, keeping the active match selected when
// `keep_selection`. Return 0 for an unknown browser.
int rb_shim_find(int browser_id,
                 const char* text_utf8,
                 int forward,
                 int match_case,
                 int find_next);
int rb_shim_stop_finding(int browser_id, int keep_selection);

#ifdef __cplusplus
}
#endif

#endif  // CMUX_RB_SHIM_H_
