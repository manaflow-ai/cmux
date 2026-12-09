//! The sidebar's layout as a handle the app keeps (`cmux_sidebar_layout_*`,
//! `cmux_layout_reducer::sidebar_layout_state`).
//!
//! A loose row's insert or removal used to cross as the JSON op
//! `sidebar_layout_fold` with every node and every row of the row's section,
//! and every row came back as JSON, on the app's main thread: the cost grew
//! with the list, not with the change. Now the rows cross once, in bytes
//! (`cmux_sidebar_layout_seed`), after the app lays the whole list out. Each
//! change then crosses with its own rows only (`cmux_sidebar_layout_apply`,
//! `cmux_sidebar_layout_resize`) and answers a delta in bytes that the app
//! reads in place: the reply's bytes are the handle's, valid until the next
//! call on it, so no buffer is sized, copied or retried.
//!
//! Every call names the token of the rows the caller holds. Another token
//! answers [`STALE`] and changes nothing: the caller seeds its rows and asks
//! again. [`REFUSED`] is a rule that cannot splice the change: nothing
//! changed, and the caller lays the list out in full. A handle is used on
//! one thread at a time.

use crate::{ERR_INVALID, ERR_NULL, ERR_PANIC, OK, input};
use cmux_layout_reducer::sidebar_layout_state::{LayoutState, Outcome};
use std::panic::{AssertUnwindSafe, catch_unwind};

/// The rule cannot splice this change: nothing changed.
pub const REFUSED: i32 = 1;
/// The token is not the held rows': nothing changed; seed, then ask again.
pub const STALE: i32 = 2;

/// The rows one sidebar list shows.
pub struct Layout(LayoutState);

fn code(outcome: Outcome) -> i32 {
    match outcome {
        Outcome::Applied => OK,
        Outcome::Refused => REFUSED,
        Outcome::Stale => STALE,
        Outcome::Invalid => ERR_INVALID,
    }
}

/// A panic may have left the rows half changed: they are dropped, so the
/// next call is stale and the caller seeds again.
fn guarded(layout: &mut Layout, call: impl FnOnce(&mut LayoutState) -> i32) -> i32 {
    match catch_unwind(AssertUnwindSafe(|| call(&mut layout.0))) {
        Ok(code) => code,
        Err(_) => {
            layout.0.clear();
            ERR_PANIC
        }
    }
}

/// A layout handle holding no rows. Free it with `cmux_sidebar_layout_free`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_sidebar_layout_new() -> *mut Layout {
    Box::into_raw(Box::new(Layout(LayoutState::new())))
}

/// # Safety
///
/// `layout` is null or a pointer from `cmux_sidebar_layout_new` not freed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_sidebar_layout_free(layout: *mut Layout) {
    if !layout.is_null() {
        // SAFETY: the pointer came from Box::into_raw and is freed once.
        drop(unsafe { Box::from_raw(layout) });
    }
}

/// The metrics and options the list lays out with: the JSON of
/// `{metrics, options}`. OK, or ERR_INVALID (the handle then has no config
/// and every change is stale).
///
/// # Safety
///
/// `layout` is a live handle and `config` points to `config_len` readable
/// bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_sidebar_layout_configure(
    layout: *mut Layout,
    config: *const u8,
    config_len: usize,
) -> i32 {
    // SAFETY: a live handle from cmux_sidebar_layout_new, used on one thread.
    let Some(layout) = (unsafe { layout.as_mut() }) else { return ERR_NULL };
    // SAFETY: forwarded from the C caller's contract.
    let Some(config) = (unsafe { input(config, config_len) }) else { return ERR_NULL };
    guarded(layout, |state| if state.configure(config) { OK } else { ERR_INVALID })
}

/// Takes the app's rows (`sidebar_layout_bytes`' layout) and answers their
/// token, never 0; 0 when the bytes are not a layout (the handle then holds
/// no rows).
///
/// # Safety
///
/// `layout` is a live handle and `rows` points to `rows_len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_sidebar_layout_seed(
    layout: *mut Layout,
    rows: *const u8,
    rows_len: usize,
) -> u64 {
    // SAFETY: a live handle from cmux_sidebar_layout_new, used on one thread.
    let Some(layout) = (unsafe { layout.as_mut() }) else { return 0 };
    // SAFETY: forwarded from the C caller's contract.
    let Some(rows) = (unsafe { input(rows, rows_len) }) else { return 0 };
    match catch_unwind(AssertUnwindSafe(|| layout.0.seed(rows))) {
        Ok(token) => token,
        Err(_) => {
            layout.0.clear();
            0
        }
    }
}

/// One change (the JSON of a `sidebar_layout_state::Op`) to the rows `token`
/// names. OK: `*reply` and `*reply_len` are the delta, the handle's own bytes
/// until the next call on it, and `*next_token` the rows' new token. REFUSED,
/// STALE or an error: nothing changed and nothing is written.
///
/// # Safety
///
/// `layout` is a live handle, `request` points to `request_len` readable
/// bytes, and `reply`, `reply_len` and `next_token` are writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_sidebar_layout_apply(
    layout: *mut Layout,
    token: u64,
    request: *const u8,
    request_len: usize,
    reply: *mut *const u8,
    reply_len: *mut usize,
    next_token: *mut u64,
) -> i32 {
    // SAFETY: a live handle from cmux_sidebar_layout_new, used on one thread.
    let Some(layout) = (unsafe { layout.as_mut() }) else { return ERR_NULL };
    // SAFETY: forwarded from the C caller's contract.
    let Some(request) = (unsafe { input(request, request_len) }) else { return ERR_NULL };
    if reply.is_null() || reply_len.is_null() || next_token.is_null() {
        return ERR_NULL;
    }
    let result = guarded(layout, |state| code(state.apply(token, request)));
    if result == OK {
        let delta = layout.0.reply();
        // SAFETY: checked non-null; writable by the caller's contract. The
        // bytes live in the handle until its next call.
        unsafe {
            *reply = delta.as_ptr();
            *reply_len = delta.len();
            *next_token = layout.0.token();
        }
    }
    result
}

/// The row at `position` of the rows `token` names takes `height`; the rows
/// after it move by the difference. OK: `*next_token` is the rows' new token.
/// REFUSED: no row is there.
///
/// # Safety
///
/// `layout` is a live handle and `next_token` is writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_sidebar_layout_resize(
    layout: *mut Layout,
    token: u64,
    position: u32,
    height: f64,
    next_token: *mut u64,
) -> i32 {
    // SAFETY: a live handle from cmux_sidebar_layout_new, used on one thread.
    let Some(layout) = (unsafe { layout.as_mut() }) else { return ERR_NULL };
    if next_token.is_null() {
        return ERR_NULL;
    }
    let Ok(position) = usize::try_from(position) else { return ERR_INVALID };
    let result = guarded(layout, |state| code(state.resize(token, position, height)));
    if result == OK {
        // SAFETY: checked non-null; writable by the caller's contract.
        unsafe { *next_token = layout.0.token() };
    }
    result
}
