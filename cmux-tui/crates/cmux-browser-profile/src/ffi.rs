//! The C ABI of the browser profile lifecycle for the macOS app
//! (`include/cmux_browser_profile.h`, Swift module `CCmuxBrowserProfileFFI`),
//! linked into the app through cmux-app-ffi.
//!
//! One handle per profile root. The app's launch, before `CefInitialize`:
//! `new` -> `acquire` (HELD_ELSEWHERE: another instance has the root; `wait_for_release`) -> `plan` with the
//! engine -> by the plan's `kind`: `migrate`: `begin_migration`, the key-tag re-encryption, `commit` (or
//! `rollback`); `corrupt_recovering`: `recover`; then `open`, which says which folder Chromium gets and whether
//! encryption must be unavailable. After the cookie store loaded: `check_after_open`. On Clear Browsing Data
//! (all time): `record_clear`. At quit, after Chromium shut down: `close`. `flush_due` needs no handle.
//!
//! Every call that reports more than a state writes one JSON object to `*out_json` (when `out_json` is not
//! null): a NUL-terminated string the caller frees with `cmux_browser_profile_string_free`. A failed call
//! leaves the state as it was and writes `{"error": "..."}`. None unwinds across the boundary.

use crate::flush::{FlushEvent, flush_due};
use crate::plan::EngineInfo;
use crate::root::{
    AcquireError, Closed, Locked, Migrating, NotAcquired, Open, OpenMode, ProfileRoot,
};
use crate::state::ProfileState;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::ffi::{CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::time::Duration;

/// Bumped on any change to a type, a function or a JSON shape.
pub const CMUX_BROWSER_PROFILE_ABI_VERSION: u32 = 1;

/// The plain lifecycle state (crate::ProfileState).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CmuxBrowserProfileState {
    Created,
    Closed,
    Locked,
    Migrating,
    Open,
    Closing,
    CorruptRecovering,
    HeldElsewhere,
    DowngradeCopy,
    Refused,
}

impl From<ProfileState> for CmuxBrowserProfileState {
    fn from(s: ProfileState) -> Self {
        match s {
            ProfileState::Created => CmuxBrowserProfileState::Created,
            ProfileState::Closed => CmuxBrowserProfileState::Closed,
            ProfileState::Locked => CmuxBrowserProfileState::Locked,
            ProfileState::Migrating => CmuxBrowserProfileState::Migrating,
            ProfileState::Open => CmuxBrowserProfileState::Open,
            ProfileState::Closing => CmuxBrowserProfileState::Closing,
            ProfileState::CorruptRecovering => CmuxBrowserProfileState::CorruptRecovering,
            ProfileState::HeldElsewhere => CmuxBrowserProfileState::HeldElsewhere,
            ProfileState::DowngradeCopy => CmuxBrowserProfileState::DowngradeCopy,
            ProfileState::Refused => CmuxBrowserProfileState::Refused,
        }
    }
}

/// An app event that may call for a cookie store flush (crate::FlushEvent).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CmuxBrowserProfileFlushEvent {
    Quit,
    Sleep,
    UpdateRelaunch,
    AppResignActive,
    Periodic,
}

/// A profile root's lifecycle handle.
pub struct CmuxBrowserProfile {
    slot: Slot,
}

enum Slot {
    Created(ProfileRoot<Closed>),
    Closed(ProfileRoot<Closed>),
    Held(ProfileRoot<Closed>),
    Locked(ProfileRoot<Locked>),
    Migrating(ProfileRoot<Migrating>),
    Open(ProfileRoot<Open>),
    /// Only while a call moves the root between states; a panic mid-move leaves it (reported as Closed).
    Moving,
}

impl CmuxBrowserProfile {
    fn state(&self) -> ProfileState {
        match &self.slot {
            Slot::Created(_) => ProfileState::Created,
            Slot::Closed(_) | Slot::Moving => ProfileState::Closed,
            Slot::Held(_) => ProfileState::HeldElsewhere,
            Slot::Locked(root) => root.state(),
            Slot::Migrating(_) => ProfileState::Migrating,
            Slot::Open(root) => root.state(),
        }
    }
    fn take(&mut self) -> Slot {
        std::mem::replace(&mut self.slot, Slot::Moving)
    }
}

fn write_out(out_json: *mut *mut c_char, value: &Value) {
    if out_json.is_null() {
        return;
    }
    let text = CString::new(value.to_string()).unwrap_or_default();
    // SAFETY: the caller passes a valid pointer to a `char *` or null (checked above).
    unsafe { *out_json = text.into_raw() };
}

fn bytes<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: the caller promises `len` readable bytes at `ptr`.
    Some(unsafe { std::slice::from_raw_parts(ptr, len) })
}

fn error(e: impl std::fmt::Display) -> Value {
    json!({ "error": e.to_string() })
}

/// Runs `f` on the handle; a null handle or a panic gives `fallback` and an error.
fn with(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
    f: impl FnOnce(&mut CmuxBrowserProfile) -> Value,
) -> CmuxBrowserProfileState {
    if profile.is_null() {
        write_out(out_json, &error("null handle"));
        return CmuxBrowserProfileState::Closed;
    }
    // SAFETY: a handle from `cmux_browser_profile_new`, not yet freed, used from one thread at a time.
    let handle = unsafe { &mut *profile };
    match catch_unwind(AssertUnwindSafe(|| f(handle))) {
        Ok(value) => write_out(out_json, &value),
        Err(_) => write_out(out_json, &error("panic in cmux-browser-profile")),
    }
    handle.state().into()
}

/// `CMUX_BROWSER_PROFILE_ABI_VERSION`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_browser_profile_abi_version() -> u32 {
    CMUX_BROWSER_PROFILE_ABI_VERSION
}

/// A handle for the root in `config` (JSON `{"root": "<abs path>/Chromium", "bundle_id", "app_version"}`), in
/// state CREATED; null for a config it cannot read. Free with `cmux_browser_profile_free`.
///
/// # Safety
/// `config` points to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_new(
    config: *const u8,
    len: usize,
) -> *mut CmuxBrowserProfile {
    catch_unwind(|| {
        let value: Value = serde_json::from_slice(bytes(config, len)?).ok()?;
        let root = value.get("root")?.as_str()?;
        let bundle_id = value.get("bundle_id")?.as_str()?;
        let app_version = value.get("app_version").and_then(Value::as_str).unwrap_or_default();
        if root.is_empty() || !root.starts_with('/') {
            return None;
        }
        let profile = ProfileRoot::new(root, bundle_id, app_version);
        Some(Box::into_raw(Box::new(CmuxBrowserProfile { slot: Slot::Created(profile) })))
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}

fn acquire_into(
    handle: &mut CmuxBrowserProfile,
    take: impl FnOnce(ProfileRoot<Closed>) -> Result<ProfileRoot<Locked>, NotAcquired>,
) -> Value {
    match handle.take() {
        Slot::Created(root) | Slot::Closed(root) | Slot::Held(root) => match take(root) {
            Ok(locked) => {
                let stamp = serde_json::to_value(locked.stamp()).unwrap_or(Value::Null);
                handle.slot = Slot::Locked(locked);
                json!({ "state": "locked", "stamp": stamp })
            }
            Err(NotAcquired { root, error: AcquireError::HeldElsewhere(other) }) => {
                handle.slot = Slot::Held(root);
                json!({ "state": "held_elsewhere", "holder": other.holder })
            }
            Err(NotAcquired { root, error: AcquireError::Io(e) }) => {
                handle.slot = Slot::Closed(root);
                error(e)
            }
        },
        other => {
            handle.slot = other;
            error("acquire needs a root that is not held by this handle")
        }
    }
}

/// Takes the root's single-writer lock: LOCKED, or HELD_ELSEWHERE with `{"holder": {pid, bundle_id,
/// app_version, started_at}}`. `*out_json`: `{"state", "stamp"?}` or `{"state", "holder"}`.
///
/// # Safety
/// `profile` is a live handle; `out_json` is null or points to a writable `char *`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_acquire(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| acquire_into(h, ProfileRoot::acquire))
}

/// As `acquire`, waiting up to `timeout_ms` for the holder to release the root (a closing instance's handoff).
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_wait_for_release(
    profile: *mut CmuxBrowserProfile,
    timeout_ms: u64,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| {
        acquire_into(h, |root| root.wait_for_release(Duration::from_millis(timeout_ms)))
    })
}

/// Plans the launch of the engine in `engine_json` (`{"chromium_major", "cef_version", "key_tag": "v10"|"v11",
/// "key_check", "cookie_db_version"?: 24, "login_db_version"?: 43}`). `*out_json` is the plan:
/// `{"kind":"open"}`, `{"kind":"migrate","from_major","to_major","from_key_tag","to_key_tag"}`,
/// `{"kind":"downgrade_copy","path","stamp_major","engine_major","reason"}`, `{"kind":"refused","reason"}` or
/// `{"kind":"corrupt_recovering","reason":"interrupted_migration"|"quick_check_failed","stores","snapshot"}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`; `engine_json` points to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_plan(
    profile: *mut CmuxBrowserProfile,
    engine_json: *const u8,
    len: usize,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| {
        let engine: EngineInfo = match bytes(engine_json, len).map(serde_json::from_slice) {
            Some(Ok(engine)) => engine,
            Some(Err(e)) => return error(e),
            None => return error("null engine"),
        };
        match &mut h.slot {
            Slot::Locked(root) => serde_json::to_value(root.plan(engine)).unwrap_or(Value::Null),
            _ => error("plan needs a locked root"),
        }
    })
}

/// Starts the planned migration: snapshots every store first. `*out_json`: `{"snapshot": "<path>"|null}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_begin_migration(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| match h.take() {
        Slot::Locked(root) => match root.begin_migration() {
            Ok(migrating) => {
                let snap = migrating.snapshot().map(|s| s.path.to_string_lossy().into_owned());
                h.slot = Slot::Migrating(migrating);
                json!({ "snapshot": snap })
            }
            Err((root, e)) => {
                h.slot = Slot::Locked(root);
                error(e)
            }
        },
        other => {
            h.slot = other;
            error("begin_migration needs a locked root")
        }
    })
}

fn plan_value(root: &ProfileRoot<Locked>) -> Value {
    serde_json::to_value(root.last_plan()).unwrap_or(Value::Null)
}

/// The migration succeeded: the stamp names the new engine. `*out_json`: `{"plan": <the plan now>}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_commit(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| match h.take() {
        Slot::Migrating(root) => match root.commit() {
            Ok(locked) => {
                let plan = plan_value(&locked);
                h.slot = Slot::Locked(locked);
                json!({ "plan": plan })
            }
            Err((root, e)) => {
                h.slot = Slot::Migrating(root);
                error(e)
            }
        },
        other => {
            h.slot = other;
            error("commit needs a migrating root")
        }
    })
}

/// The migration failed: the snapshot is put back byte for byte and the plan is `refused` (start Chromium with
/// encryption unavailable). `*out_json`: `{"plan"}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_rollback(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| match h.take() {
        Slot::Migrating(root) => match root.rollback() {
            Ok(locked) => {
                let plan = plan_value(&locked);
                h.slot = Slot::Locked(locked);
                json!({ "plan": plan })
            }
            Err((root, e)) => {
                h.slot = Slot::Migrating(root);
                error(e)
            }
        },
        other => {
            h.slot = other;
            error("rollback needs a migrating root")
        }
    })
}

/// Runs a `corrupt_recovering` plan (restores from the newest snapshot) and plans again.
/// `*out_json`: `{"restored": ["<profile>/<file>"], "plan"}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_recover(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| match &mut h.slot {
        Slot::Locked(root) => match root.recover() {
            Ok(restored) => json!({ "restored": restored, "plan": plan_value(root) }),
            Err(e) => error(e),
        },
        _ => error("recover needs a locked root"),
    })
}

/// Takes a snapshot of every store now (the app's backup before a new version's first launch, #78408's policy)
/// and applies the retention. `reason` is UTF-8 (`reason_len` bytes). `*out_json`: `{"snapshot": path|null}`.
///
/// # Safety
/// As `cmux_browser_profile_acquire`; `reason` points to `reason_len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_snapshot(
    profile: *mut CmuxBrowserProfile,
    reason: *const u8,
    reason_len: usize,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| {
        let reason =
            bytes(reason, reason_len).map(String::from_utf8_lossy).unwrap_or_default().into_owned();
        match &h.slot {
            Slot::Locked(root) => {
                match root.snapshot(if reason.is_empty() { "app" } else { &reason }) {
                    Ok(s) => json!({ "snapshot": s.map(|s| s.path) }),
                    Err(e) => error(e),
                }
            }
            _ => error("snapshot needs a locked root"),
        }
    })
}

/// Opens the root under the last plan. `*out_json`: `{"chromium_root": path, "mode": "normal"|"refused"|
/// "downgrade_copy", "encryption_unavailable": bool}`: give Chromium `chromium_root`, and when
/// `encryption_unavailable`, start it with `--cmux-mock-keychain-unavailable`. State OPEN, REFUSED or
/// DOWNGRADE_COPY.
///
/// # Safety
/// As `cmux_browser_profile_acquire`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_open(
    profile: *mut CmuxBrowserProfile,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| match h.take() {
        Slot::Locked(root) => match root.open() {
            Ok(open) => {
                let mode = match open.mode() {
                    OpenMode::Normal => "normal",
                    OpenMode::Refused => "refused",
                    OpenMode::DowngradeCopy => "downgrade_copy",
                };
                let value = json!({
                    "chromium_root": open.chromium_root(),
                    "mode": mode,
                    "encryption_unavailable": open.mode() == OpenMode::Refused,
                });
                h.slot = Slot::Open(open);
                value
            }
            Err((root, e)) => {
                h.slot = Slot::Locked(root);
                error(e)
            }
        },
        other => {
            h.slot = other;
            error("open needs a locked root")
        }
    })
}

fn counts(ptr: *const u8, len: usize) -> Result<Option<BTreeMap<String, u64>>, String> {
    match bytes(ptr, len) {
        None => Ok(None),
        Some(b) => serde_json::from_slice(b).map(Some).map_err(|e| e.to_string()),
    }
}

/// Closes an open root after Chromium shut down: writes the clean-close stamp with `counts_json`
/// (`{"<profile folder>": persistent cookie rows}`; null: counted from the files) and releases the lock.
/// `*out_json`: `{}` or `{"error"}` (the lock is released either way; state CLOSED).
///
/// # Safety
/// As `cmux_browser_profile_acquire`; `counts_json` is null or points to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_close(
    profile: *mut CmuxBrowserProfile,
    counts_json: *const u8,
    len: usize,
    out_json: *mut *mut c_char,
) -> CmuxBrowserProfileState {
    with(profile, out_json, |h| {
        let counts = match counts(counts_json, len) {
            Ok(c) => c,
            Err(e) => return error(e),
        };
        match h.take() {
            Slot::Open(root) => {
                let (closed, written) = root.close(counts.as_ref());
                h.slot = Slot::Closed(closed);
                written.map_or_else(error, |()| json!({}))
            }
            Slot::Locked(root) => {
                h.slot = Slot::Closed(root.release());
                json!({})
            }
            other => {
                h.slot = other;
                error("close needs an open or locked root")
            }
        }
    })
}

/// The handle's state.
///
/// # Safety
/// `profile` is null (CLOSED) or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_state(
    profile: *const CmuxBrowserProfile,
) -> CmuxBrowserProfileState {
    if profile.is_null() {
        return CmuxBrowserProfileState::Closed;
    }
    // SAFETY: a live handle.
    unsafe { &*profile }.state().into()
}

/// Compares `counts_json` (`{"<profile folder>": persistent cookie rows}` as Chromium loaded them) with the last
/// clean close. True when a profile lost at least 20 rows and 30 % (not after a recorded clear); `*out_json` is
/// then `{"profile","before","after","from_version","to_version","from_major","to_major","key_tag_changed"}`,
/// else `null`.
///
/// # Safety
/// As `cmux_browser_profile_close`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_check_after_open(
    profile: *mut CmuxBrowserProfile,
    counts_json: *const u8,
    len: usize,
    out_json: *mut *mut c_char,
) -> bool {
    let mut dropped = false;
    with(profile, out_json, |h| {
        let counts = match counts(counts_json, len) {
            Ok(Some(c)) => c,
            Ok(None) => return error("null counts"),
            Err(e) => return error(e),
        };
        match &h.slot {
            Slot::Open(root) => match root.check_after_open(&counts) {
                Some(drop) => {
                    dropped = true;
                    serde_json::to_value(drop).unwrap_or(Value::Null)
                }
                None => Value::Null,
            },
            _ => error("check_after_open needs an open root"),
        }
    });
    dropped
}

/// The person cleared `profile_dir`'s cookies for all time (UTF-8 folder name, `len` bytes): a drop from here is
/// not reported, and the snapshots forget that profile's cookies. False when not open or not written.
///
/// # Safety
/// `profile` is a live handle; `profile_dir` points to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_record_clear(
    profile: *mut CmuxBrowserProfile,
    profile_dir: *const u8,
    len: usize,
) -> bool {
    let mut ok = false;
    with(profile, std::ptr::null_mut(), |h| {
        let Some(name) = bytes(profile_dir, len).and_then(|b| std::str::from_utf8(b).ok()) else {
            return Value::Null;
        };
        if name.is_empty() || name.contains('/') || name == ".." {
            return Value::Null;
        }
        if let Slot::Open(root) = &mut h.slot {
            ok = root.record_clear(name).is_ok();
        }
        Value::Null
    });
    ok
}

/// Whether to flush the cookie store (`CefCookieManager::FlushStore`) at `event`,
/// `seconds_since_last_flush` after the last flush (UINT64_MAX: never).
#[unsafe(no_mangle)]
pub extern "C" fn cmux_browser_profile_flush_due(
    event: CmuxBrowserProfileFlushEvent,
    seconds_since_last_flush: u64,
) -> bool {
    let event = match event {
        CmuxBrowserProfileFlushEvent::Quit => FlushEvent::Quit,
        CmuxBrowserProfileFlushEvent::Sleep => FlushEvent::Sleep,
        CmuxBrowserProfileFlushEvent::UpdateRelaunch => FlushEvent::UpdateRelaunch,
        CmuxBrowserProfileFlushEvent::AppResignActive => FlushEvent::AppResignActive,
        CmuxBrowserProfileFlushEvent::Periodic => FlushEvent::Periodic,
    };
    flush_due(event, seconds_since_last_flush)
}

/// Frees a string from `*out_json`. Null is fine.
///
/// # Safety
/// `json` is null or a string this library wrote, not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_string_free(json: *mut c_char) {
    if !json.is_null() {
        // SAFETY: made by CString::into_raw in write_out.
        drop(unsafe { CString::from_raw(json) });
    }
}

/// Frees the handle; a held lock is released (the stamp is not written: an open root stays an unclean close).
///
/// # Safety
/// `profile` is null or a live handle, not used after.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_browser_profile_free(profile: *mut CmuxBrowserProfile) {
    if !profile.is_null() {
        // SAFETY: from Box::into_raw in cmux_browser_profile_new.
        let _ = catch_unwind(AssertUnwindSafe(|| drop(unsafe { Box::from_raw(profile) })));
    }
}
