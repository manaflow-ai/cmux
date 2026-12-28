//! CEF shim callbacks for `--serve`. Split out of `serve.rs` to keep each file
//! focused and well below the file-size budget.

use std::ffi::{CStr, c_char, c_int, c_void};
use std::time::Instant;

use cmux_rd_core::flow::Rect;
use cmux_rd_proto::SERVICE_REMOTE_BROWSER;
use cmux_rd_proto::control::Control as RdControl;
use serde_json::json;

use crate::ffi::{
    RbFrame, rb_shim_close_tab, rb_shim_context_menu_result, rb_shim_dialog_result,
    rb_shim_popup_menu_result,
};
use crate::shim_ui;
use crate::tab::{HostTab, PageChange, fork_surface_kind};

use super::{Lease, dispatch, emit};

pub(super) unsafe extern "C" fn on_tab_created(_: *mut c_void, request: c_int, browser: c_int) {
    dispatch(move |h| {
        let key = u32::try_from(request).unwrap_or(0);
        let Some(slot) = h.slots.get_mut(&key) else {
            // Its tab closed before the browser came: close the browser now.
            if let Some(id) = h.closing_requests.remove(&key) {
                h.closing.insert(browser, id);
            }
            // SAFETY: plain value; UI thread.
            unsafe { rb_shim_close_tab(browser) };
            return;
        };
        slot.tab.tab_created(browser, &mut slot.shim());
        slot.refresh();
    });
}

pub(super) unsafe extern "C" fn on_tab_closed(_: *mut c_void, browser: c_int) {
    dispatch(move |h| {
        if let Some(id) = h.closing.remove(&browser) {
            emit(json!({"tab": id, "closed": true}));
        }
    });
}

/// A page fact for the viewer (`rb.page`). Title and URL changes come once
/// the tab has its view: a capture the shim refused before starts now.
fn page_changed(browser: c_int, change: PageChange) {
    dispatch(move |h| {
        let shared = h.opts.shared;
        let Some(slot) = h.slot_of_browser(browser) else { return };
        if shared && let PageChange::Url(url) = &change {
            emit(json!({"tab": slot.id, "url": url}));
        }
        slot.tab.retry_capture(&mut slot.shim());
        slot.refresh();
        let out = slot.tab.page_changed(change);
        slot.send_rb(out.into_iter().collect());
    });
}

pub(super) unsafe extern "C" fn on_title(_: *mut c_void, browser: c_int, title: *const c_char) {
    page_changed(browser, PageChange::Title(text(title).unwrap_or_default()));
}

pub(super) unsafe extern "C" fn on_url(_: *mut c_void, browser: c_int, url: *const c_char) {
    let url = text(url).unwrap_or_default();
    eprintln!("serve: page {url}");
    page_changed(browser, PageChange::Url(url));
}

pub(super) unsafe extern "C" fn on_loading_state(
    _: *mut c_void,
    browser: c_int,
    loading: c_int,
    can_go_back: c_int,
    can_go_forward: c_int,
) {
    page_changed(
        browser,
        PageChange::Loading {
            loading: loading != 0,
            can_go_back: can_go_back != 0,
            can_go_forward: can_go_forward != 0,
        },
    );
}

pub(super) unsafe extern "C" fn on_cursor(_: *mut c_void, browser: c_int, cef_type: c_int) {
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.cursor_changed(cef_type);
        slot.send_rb(out.into_iter().collect());
    });
}

/// A key the page did not handle: the viewer runs its own action for it
/// (`rb.key_unhandled` names the last key-down's input seq).
pub(super) unsafe extern "C" fn on_key_unhandled(
    _: *mut c_void,
    browser: c_int,
    _code: *const c_char,
    _modifiers: c_int,
) {
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.key_unhandled();
        slot.send_rb(out.into_iter().collect());
    });
}

/// The page asked for a new tab or window (the shim cancelled the native
/// popup): the App opens it as a remote tab of its own (`rb.open_tab`).
pub(super) unsafe extern "C" fn on_open_tab(
    _: *mut c_void,
    browser: c_int,
    url: *const c_char,
    disposition: c_int,
    user_gesture: c_int,
) {
    let url = text(url).unwrap_or_default();
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.popup_requested(&url, disposition, user_gesture != 0);
        if out.is_none() {
            eprintln!("serve: page open with disposition {disposition} opens no tab");
        }
        slot.send_rb(out.into_iter().collect());
    });
}

/// May this `file:` URL load (the shim's check before every file navigation or
/// subresource; any thread)?
pub(super) unsafe extern "C" fn on_file_load(_: *mut c_void, url: *const c_char) -> c_int {
    let url = text(url).unwrap_or_default();
    let allowed = crate::file_policy::check(&url);
    if !allowed {
        eprintln!("serve: refused a file load outside the policy");
    }
    c_int::from(allowed)
}

/// The focused field changed: the viewer raises its keyboard and keeps the
/// caret in view (`rb.text_input`).
pub(super) unsafe extern "C" fn on_text_input(
    _: *mut c_void,
    browser: c_int,
    input_type: c_int,
    rects: *const c_int,
    rect_count: c_int,
    caret: *const c_int,
) {
    let count = usize::try_from(rect_count).unwrap_or(0).min(64);
    let rects: Vec<[i32; 4]> = if rects.is_null() || count == 0 {
        Vec::new()
    } else {
        // SAFETY: the shim passes `rect_count` rects of four ints, valid for the call.
        unsafe { std::slice::from_raw_parts(rects, count * 4) }
            .chunks_exact(4)
            .filter_map(|r| <[i32; 4]>::try_from(r).ok())
            .collect()
    };
    let caret = if caret.is_null() {
        None
    } else {
        // SAFETY: a non-NULL caret is four ints, valid for the call.
        let c = unsafe { std::slice::from_raw_parts(caret, 4) };
        <[i32; 4]>::try_from(c).ok()
    };
    let body = crate::file_policy::text_input(input_type, &rects, caret);
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        slot.send_rd(&RdControl::Service { service: SERVICE_REMOTE_BROWSER.into(), body });
    });
}

/// A C string of a shim callback (valid for the call), or `None` for NULL.
fn text(p: *const c_char) -> Option<String> {
    // SAFETY: the shim passes NUL-terminated strings valid for the call.
    (!p.is_null()).then(|| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

/// A page context menu: shown on the viewer with an rb token (or cancelled
/// in Chromium when the menu is refused).
pub(super) unsafe extern "C" fn on_context_menu(
    _: *mut c_void,
    browser: c_int,
    token: i64,
    x: c_int,
    y: c_int,
    items: *const c_char,
) {
    let menu = shim_ui::context_menu(x, y, &text(items).unwrap_or_default());
    dispatch(move |h| {
        let slot = h.slot_of_browser(browser);
        match (menu, slot) {
            (Ok(menu), Some(slot)) => {
                let out = slot.tab.menu_opened(token, menu, &mut slot.shim());
                slot.send_rb(out);
            }
            (menu, _) => {
                if let Err(e) = menu {
                    eprintln!("serve: context menu JSON: {e}");
                }
                // SAFETY: plain values; UI thread. Cancels so Chromium does not wait.
                unsafe { rb_shim_context_menu_result(token, -1) };
            }
        }
    });
}

/// A `<select>` popup, or (NULL items) the page closed the popup itself.
#[allow(clippy::too_many_arguments)]
pub(super) unsafe extern "C" fn on_popup_menu(
    _: *mut c_void,
    browser: c_int,
    token: i64,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    items: *const c_char,
    selected: c_int,
    multiple: c_int,
) {
    let Some(items) = text(items) else {
        dispatch(move |h| {
            let Some(slot) = h.slot_of_browser(browser) else { return };
            let out = slot.tab.menu_closed_by_page(token);
            slot.send_rb(out);
        });
        return;
    };
    let menu = shim_ui::select_menu(x, y, width, height, &items, selected, multiple != 0);
    dispatch(move |h| {
        let slot = h.slot_of_browser(browser);
        match (menu, slot) {
            (Ok(menu), Some(slot)) => {
                let out = slot.tab.menu_opened(token, menu, &mut slot.shim());
                slot.send_rb(out);
            }
            (menu, _) => {
                if let Err(e) = menu {
                    eprintln!("serve: popup menu JSON: {e}");
                }
                // SAFETY: a null array with a negative count cancels; UI thread.
                unsafe { rb_shim_popup_menu_result(token, std::ptr::null(), -1) };
            }
        }
    });
}

/// A JS dialog: shown on the viewer with an rb token (an unknown kind is
/// dismissed in Chromium).
#[allow(clippy::too_many_arguments)]
pub(super) unsafe extern "C" fn on_dialog(
    _: *mut c_void,
    browser: c_int,
    token: i64,
    kind: *const c_char,
    origin: *const c_char,
    message: *const c_char,
    default_text: *const c_char,
    is_reload: c_int,
) {
    let dialog = shim_ui::dialog(
        &text(kind).unwrap_or_default(),
        &text(origin).unwrap_or_default(),
        &text(message).unwrap_or_default(),
        text(default_text).as_deref(),
        is_reload != 0,
    );
    dispatch(move |h| {
        let slot = h.slot_of_browser(browser);
        match (dialog, slot) {
            (Some(dialog), Some(slot)) => {
                let out = slot.tab.dialog_opened(token, dialog, &mut slot.shim());
                slot.send_rb(out);
            }
            _ => {
                // SAFETY: plain values; UI thread.
                unsafe { rb_shim_dialog_result(token, 0, std::ptr::null()) };
            }
        }
    });
}

pub(super) unsafe extern "C" fn on_dialog_reset(_: *mut c_void, browser: c_int) {
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.dialog_reset();
        slot.send_rb(out);
    });
}

/// Chromium dropped one dialog without an answer (its frame went away, or
/// the tab closed): the viewers close it (`rb.dialog.cancel`).
pub(super) unsafe extern "C" fn on_dialog_dropped(_: *mut c_void, browser: c_int, token: i64) {
    eprintln!("serve: dialog {token} dropped by the page");
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.dialog_dropped(token);
        slot.send_rb(out);
    });
}

/// A find result of the running search (`rb.find.result` when it moved).
/// The page's background facts changed (the shim's page reader, at load and
/// when the page changes them): `rb.page` with the page's own background when
/// the color it resolves to moved (`page_color.rs`).
pub(super) unsafe extern "C" fn on_page_colors(
    _: *mut c_void,
    browser: c_int,
    facts: *const c_char,
) {
    let Some(color) = text(facts).as_deref().and_then(crate::page_color::background) else {
        return;
    };
    page_changed(browser, PageChange::Background(color));
}

pub(super) unsafe extern "C" fn on_find_result(
    _: *mut c_void,
    browser: c_int,
    count: c_int,
    active: c_int,
    _final_update: c_int,
) {
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let out = slot.tab.find_result(count, active);
        slot.send_rb(out.into_iter().collect());
    });
}

pub(super) unsafe extern "C" fn on_frame(_: *mut c_void, browser: c_int, f: *const RbFrame) {
    // SAFETY: valid for the call.
    let f = unsafe { &*f };
    let lease = Lease {
        lease: f.lease,
        surface: f.io_surface,
        width: u32::try_from(f.coded_width).unwrap_or(0),
        height: u32::try_from(f.coded_height).unwrap_or(0),
    };
    if f.io_surface.is_null() {
        return; // CPU frames are the Linux host's (dropping releases).
    }
    let damage = frame_damage(f, lease.width, lease.height);
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        if !slot.first_frame_seen {
            slot.first_frame_seen = true;
            let replies = slot.tab.first_frame(&mut slot.shim());
            slot.send_rb(replies);
        }
        let now = slot.now();
        let Some(v) = slot.viewer.as_mut() else { return };
        slot.refresh_wanted = false;
        let call = Instant::now();
        let out = v.pump.frame(lease, damage, now, now);
        let call_us = u64::try_from(call.elapsed().as_micros()).unwrap_or(u64::MAX);
        slot.apply_timed(out, Some(call_us));
        h.arm();
    });
}

/// A popup surface opened, moved or went (RP7).
#[allow(clippy::too_many_arguments)]
pub(super) unsafe extern "C" fn on_surface(
    _: *mut c_void,
    browser: c_int,
    surface: c_int,
    kind: c_int,
    visible: c_int,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
) {
    let Ok(surface) = u32::try_from(surface) else { return };
    let Some(kind) = fork_surface_kind(kind) else {
        eprintln!("serve: surface {surface} kind {kind} ignored");
        return;
    };
    let anchor = HostTab::anchor(x, y, width, height);
    eprintln!("serve: surface {surface} visible {visible} at {x},{y} {width}x{height}");
    dispatch(move |h| {
        let Some(slot) = h.slot_of_browser(browser) else { return };
        let outs = slot.tab.surface_changed(surface, kind, visible != 0, anchor, &mut slot.shim());
        slot.surface_outs(outs);
    });
}

/// A captured frame of a popup surface: the first one (or one of a new
/// size) shows the surface on its own stream; each is encoded there.
pub(super) unsafe extern "C" fn on_surface_frame(
    _: *mut c_void,
    surface: c_int,
    f: *const RbFrame,
) {
    // SAFETY: valid for the call.
    let f = unsafe { &*f };
    let lease = Lease {
        lease: f.lease,
        surface: f.io_surface,
        width: u32::try_from(f.coded_width).unwrap_or(0),
        height: u32::try_from(f.coded_height).unwrap_or(0),
    };
    let Ok(surface) = u32::try_from(surface) else { return };
    if f.io_surface.is_null() || lease.width == 0 || lease.height == 0 {
        return;
    }
    let damage = frame_damage(f, lease.width, lease.height);
    dispatch(move |h| {
        let Some(slot) = h.slot_of_surface(surface) else { return };
        let outs = slot.tab.surface_frame(surface, lease.width, lease.height);
        slot.surface_outs(outs);
        let Some(stream) = slot.tab.surface_stream(surface) else { return };
        let now = slot.now();
        let Some(v) = slot.viewer.as_mut() else { return };
        let call = Instant::now();
        let out = v.pump.frame_on(stream, lease, damage, now, now);
        let call_us = u64::try_from(call.elapsed().as_micros()).unwrap_or(u64::MAX);
        slot.apply_timed(out, Some(call_us));
        h.arm();
    });
}

/// The frame's update rect, or all of it.
fn frame_damage(f: &RbFrame, width: u32, height: u32) -> Rect {
    if f.has_update_rect == 0 {
        return Rect { x: 0, y: 0, width, height };
    }
    Rect {
        x: u32::try_from(f.update_x).unwrap_or(0),
        y: u32::try_from(f.update_y).unwrap_or(0),
        width: u32::try_from(f.update_width).unwrap_or(width),
        height: u32::try_from(f.update_height).unwrap_or(height),
    }
}
