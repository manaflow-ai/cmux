#ifndef CMUX_LAUNCH_SHELL_H
#define CMUX_LAUNCH_SHELL_H
/* The stage-0 launch window's plan and the input it holds for the real window
 * (cmux-tui/crates/cmux-launch-shell, src/ffi.rs). cmux-app-ffi/tests/launch_shell_header.rs checks
 * the exports. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct CmuxLaunchShellDisplay {
    double x;
    double y;
    double width;
    double height;
    double scale;
} CmuxLaunchShellDisplay;

typedef struct CmuxLaunchShellNow {
    /* NUL-terminated UTF-8: the running app's build. */
    const char *build;
    /* 0 light, 1 dark: the system's appearance now. */
    uint8_t appearance;
    const CmuxLaunchShellDisplay *displays;
    size_t display_count;
    /* NUL-terminated UTF-8: the app's Application Support folder (launch-times.jsonl). */
    const char *support_dir;
    /* NUL-terminated UTF-8 or NULL: Library/Application Support and the daemon session name, for
     * the registry id this home last saw live. NULL: unknown, no session check. */
    const char *app_support;
    const char *daemon_session;
} CmuxLaunchShellNow;

typedef struct CmuxLaunchShellPlan {
    double frame_x;
    double frame_y;
    double frame_width;
    double frame_height;
    uint8_t background_rgba[4];
    uint8_t bar_rgba[4];
    uint8_t appearance;
    /* 0 image, 1 fresh install, 2 no windows, 3 build, 4 layout, 5 scale, 6 appearance,
     * 7 image unreadable, 8 image size, 9 full screen, 10 upgrade, 11 another session. */
    uint8_t reason;
    bool shows_window;
    /* Nothing of the record is restored: the app's default frame. */
    bool uses_default_frame;
    /* The bare launch's content (Home); otherwise the plain shell when there is no image. */
    bool shows_bare;
    bool pins_frame;
    char window_id[129];
    /* Absolute; empty unless reason is 0. */
    char image_path[1025];
} CmuxLaunchShellPlan;

/* Fills out with stage 0's plan from the launch record and the image store (image_dir
 * absolute). False only for a null or non-UTF-8 argument; out then makes no window. */
bool cmux_launch_shell_plan(const char *record_path, const char *image_dir,
                            const CmuxLaunchShellNow *now, CmuxLaunchShellPlan *out);

/* kind: 1 key down, 2 key up, 3 flags changed, 4 mouse down, 5 mouse up, 6 drag, 7 scroll,
 * 8 hover, 0 other. Returns 0 pass to AppKit, 1 hold, 2 hold and swap now. */
uint8_t cmux_launch_shell_input_disposition(uint8_t kind, size_t held);

/* Whether a held event of kind is replayed to the real window at the swap: keys always; buttons,
 * drags and scrolls only when stage 0 showed the saved image and there was no mismatch. */
bool cmux_launch_shell_replays(uint8_t kind, bool showed_image, bool mismatch);

/* The relaunch cover (src/relaunch_cover.rs, src/relaunch_cover_ffi.rs): an update's relaunch, or
 * a quit that keeps sessions, shows each window's last picture at its saved frame until its live
 * content is ready. Plans and steps cross as JSON; free every returned string with
 * cmux_relaunch_cover_string_free. */
typedef struct CmuxRelaunchCoverReveal CmuxRelaunchCoverReveal;

void cmux_relaunch_cover_string_free(char *s);

/* Writes the manifest (JSON, CoverManifest) into dir atomically, after the pictures. False when
 * it is not well formed or the write failed. */
bool cmux_relaunch_cover_write(const char *dir, const char *manifest_json);

/* Takes the manifest in dir (removed whatever it held) and returns the plan as JSON (reason,
 * failed_window, windows front first). restoring_json: JSON array of the window ids this launch
 * opens. NULL only for a null or non-UTF-8 argument. */
char *cmux_relaunch_cover_take_plan(const char *dir, uint64_t now_ms, uint64_t max_age_ms,
                                    const CmuxLaunchShellDisplay *displays, size_t display_count,
                                    const char *restoring_json);

/* Removes the pictures the plan named, once every cover is gone. */
void cmux_relaunch_cover_clear(const char *dir, const char *plan_json);

/* style: 0 instant, 1 crossfade (120 ms), 2 progressive (each surface, 80 ms). NULL unless the
 * plan shows. */
CmuxRelaunchCoverReveal *cmux_relaunch_cover_reveal_new(const char *plan_json, uint8_t style,
                                                        uint64_t opened_ms);
void cmux_relaunch_cover_reveal_free(CmuxRelaunchCoverReveal *reveal);
/* Each returns a JSON array of steps: {"step":"surface","window","surface","fade_ms"} or
 * {"step":"window","window","fade_ms"}. */
char *cmux_relaunch_cover_reveal_start(CmuxRelaunchCoverReveal *reveal);
char *cmux_relaunch_cover_reveal_surface_ready(CmuxRelaunchCoverReveal *reveal, const char *window,
                                               const char *surface, uint64_t now_ms);
char *cmux_relaunch_cover_reveal_mismatch(CmuxRelaunchCoverReveal *reveal, const char *window);
/* next_deadline_ms: when to call again, 0 when every cover is gone. */
char *cmux_relaunch_cover_reveal_tick(CmuxRelaunchCoverReveal *reveal, uint64_t now_ms,
                                      uint64_t *next_deadline_ms);

/* A rectangle in screen points (AppKit's coordinates). */
typedef struct CmuxLaunchShellRect {
    double x;
    double y;
    double width;
    double height;
} CmuxLaunchShellRect;

/* A restored window's frame on today's displays (src/placement.rs restored_frame). visible: each
 * display's visible frame, main first; saved: the saved display's index among them, or -1. */
CmuxLaunchShellRect cmux_launch_shell_restored_frame(CmuxLaunchShellRect frame,
                                                     const CmuxLaunchShellRect *visible,
                                                     size_t count, intptr_t saved,
                                                     bool display_gone);

/* Whether a launch window already on screen at shown keeps it rather than move to target. */
bool cmux_launch_shell_keeps_shown_frame(CmuxLaunchShellRect shown, CmuxLaunchShellRect target,
                                         const CmuxLaunchShellRect *visible, size_t count);

/* Whether the title bar of frame shows at least 40 x 10 points on visible: enough to drag. */
bool cmux_launch_shell_can_grab_title_bar(CmuxLaunchShellRect frame, CmuxLaunchShellRect visible);

#ifdef __cplusplus
}
#endif
#endif
