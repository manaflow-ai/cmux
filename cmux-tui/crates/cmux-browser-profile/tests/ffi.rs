//! The C ABI end to end, as the app calls it: new, acquire, plan, migrate, open, check, clear, close.

mod common;

use cmux_browser_profile::ffi::*;
use common::*;
use serde_json::Value;
use std::ffi::{CStr, c_char};

fn take(out: *mut c_char) -> Value {
    assert!(!out.is_null());
    let value = serde_json::from_str(unsafe { CStr::from_ptr(out) }.to_str().unwrap()).unwrap();
    unsafe { cmux_browser_profile_string_free(out) };
    value
}

fn new(root: &std::path::Path, version: &str) -> *mut CmuxBrowserProfile {
    let config = serde_json::json!({ "root": root, "bundle_id": "com.cmuxterm.app.next", "app_version": version }).to_string();
    let h = unsafe { cmux_browser_profile_new(config.as_ptr(), config.len()) };
    assert!(!h.is_null());
    h
}

#[test]
fn the_app_flow_over_the_c_abi() {
    let dir = tempfile::tempdir().unwrap();
    let root = seed_root(dir.path(), &["Profile-a"], CR154, "v10", 100);
    assert_eq!(cmux_browser_profile_abi_version(), CMUX_BROWSER_PROFILE_ABI_VERSION);
    let bad = b"{\"root\": \"relative\"}";
    assert!(unsafe { cmux_browser_profile_new(bad.as_ptr(), bad.len()) }.is_null());

    let h = new(&root, "1");
    let mut out: *mut c_char = std::ptr::null_mut();
    assert_eq!(unsafe { cmux_browser_profile_state(h) }, CmuxBrowserProfileState::Created);
    // Opening before acquire is refused and changes nothing.
    assert_eq!(unsafe { cmux_browser_profile_open(h, &mut out) }, CmuxBrowserProfileState::Created);
    assert!(take(out)["error"].is_string());

    assert_eq!(
        unsafe { cmux_browser_profile_acquire(h, &mut out) },
        CmuxBrowserProfileState::Locked
    );
    assert_eq!(take(out)["state"], "locked");
    // A second handle on the same root: held elsewhere, with the holder.
    let h2 = new(&root, "other");
    assert_eq!(
        unsafe { cmux_browser_profile_acquire(h2, &mut out) },
        CmuxBrowserProfileState::HeldElsewhere
    );
    assert_eq!(take(out)["holder"]["pid"], std::process::id());

    let engine = serde_json::to_string(&engine(CR159, "v11", "kc")).unwrap();
    unsafe { cmux_browser_profile_plan(h, engine.as_ptr(), engine.len(), &mut out) };
    let plan = take(out);
    assert_eq!(plan["kind"], "migrate");
    assert_eq!(
        unsafe { cmux_browser_profile_open(h, &mut out) },
        CmuxBrowserProfileState::Locked,
        "migrate first"
    );
    take(out);
    assert_eq!(
        unsafe { cmux_browser_profile_begin_migration(h, &mut out) },
        CmuxBrowserProfileState::Migrating
    );
    assert!(take(out)["snapshot"].is_string());
    assert_eq!(
        unsafe { cmux_browser_profile_open(h, &mut out) },
        CmuxBrowserProfileState::Migrating,
        "not mid-migration"
    );
    take(out);
    assert_eq!(
        unsafe { cmux_browser_profile_commit(h, &mut out) },
        CmuxBrowserProfileState::Locked
    );
    assert_eq!(take(out)["plan"]["kind"], "open");
    assert_eq!(unsafe { cmux_browser_profile_open(h, &mut out) }, CmuxBrowserProfileState::Open);
    let opened = take(out);
    assert_eq!(opened["mode"], "normal");
    assert_eq!(opened["encryption_unavailable"], false);
    assert_eq!(opened["chromium_root"], root.to_str().unwrap());

    let counts = br#"{"Profile-a": 40}"#;
    assert!(unsafe {
        cmux_browser_profile_check_after_open(h, counts.as_ptr(), counts.len(), &mut out)
    });
    let drop = take(out);
    assert_eq!((drop["before"].as_u64(), drop["after"].as_u64()), (Some(100), Some(40)));
    // No stamp before this launch: the baseline is the migration's own (v11), so no key change to report.
    assert_eq!(drop["key_tag_changed"], false);
    assert_eq!(drop["to_major"], CR159);
    let name = b"Profile-a";
    assert!(unsafe { cmux_browser_profile_record_clear(h, name.as_ptr(), name.len()) });
    assert!(!unsafe {
        cmux_browser_profile_check_after_open(h, counts.as_ptr(), counts.len(), &mut out)
    });
    assert_eq!(take(out), Value::Null);
    let evil = b"../x";
    assert!(!unsafe { cmux_browser_profile_record_clear(h, evil.as_ptr(), evil.len()) });

    assert_eq!(
        unsafe { cmux_browser_profile_close(h, counts.as_ptr(), counts.len(), &mut out) },
        CmuxBrowserProfileState::Closed
    );
    assert_eq!(take(out), serde_json::json!({}));
    // The handoff: the other handle takes the root now.
    assert_eq!(
        unsafe { cmux_browser_profile_wait_for_release(h2, 1000, &mut out) },
        CmuxBrowserProfileState::Locked
    );
    take(out);
    unsafe { cmux_browser_profile_free(h2) };
    unsafe { cmux_browser_profile_free(h) };
    unsafe { cmux_browser_profile_free(std::ptr::null_mut()) };
    assert_eq!(
        unsafe { cmux_browser_profile_state(std::ptr::null()) },
        CmuxBrowserProfileState::Closed
    );
}

#[test]
fn flush_policy_over_the_c_abi() {
    use CmuxBrowserProfileFlushEvent::*;
    assert!(cmux_browser_profile_flush_due(Quit, 0));
    assert!(cmux_browser_profile_flush_due(Sleep, 0));
    assert!(cmux_browser_profile_flush_due(UpdateRelaunch, 0));
    assert!(!cmux_browser_profile_flush_due(AppResignActive, 1));
    assert!(cmux_browser_profile_flush_due(AppResignActive, 60));
    assert!(!cmux_browser_profile_flush_due(Periodic, 60));
    assert!(cmux_browser_profile_flush_due(Periodic, 300));
}
