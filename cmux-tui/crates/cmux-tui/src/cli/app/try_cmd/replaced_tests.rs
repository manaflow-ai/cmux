use std::fs;
use std::path::PathBuf;

use serde_json::json;
use sha2::{Digest as _, Sha256};

use super::{TryState, live_try_state, status_if_replaced, undo_if_replaced};
use crate::cli::GlobalArgs;
use crate::cli::app::try_cmd::live::{self, Store};
use crate::cli::app::try_cmd::{status, undo};

const TRY_COMMIT: &str = "1cec498000000000000000000000000000000000";
const OLD_APP_COMMIT: &str = "1cec498";
const NEW_APP_COMMIT: &str = "0d2c1da";
const OLD_CMUX: &[u8] = b"old cmux before try";
const TRY_CMUX: &[u8] = b"try cmux binary";
const UPDATED_CMUX: &[u8] = b"updated nightly cmux binary";

fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn setup_live_try() -> (tempfile::TempDir, PathBuf, Store) {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("cmux NIGHTLY.app");
    let bin = app.join(live::BIN);
    fs::create_dir_all(&bin).unwrap();
    fs::write(
        app.join("Contents/Info.plist"),
        format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\
             <key>CFBundleIdentifier</key><string>com.cmuxterm.app.nightly</string>\
             <key>CMUXCommit</key><string>{OLD_APP_COMMIT}</string></dict></plist>\n"
        ),
    )
    .unwrap();
    fs::write(bin.join("cmux"), TRY_CMUX).unwrap();

    let store = Store { root: dir.path().join("state") };
    let backup = dir.path().join("backup-cmux");
    fs::write(&backup, OLD_CMUX).unwrap();
    store
        .record(&json!({
            "schema": 1,
            "action": "try",
            "path": "live",
            "commit": TRY_COMMIT,
            "app": app.to_string_lossy(),
            "app_commit": OLD_APP_COMMIT,
            "ok": true,
            "steps": { "files": { "cmux": sha(TRY_CMUX) } },
            "undo": { "files": { "cmux": { "copy": backup.to_string_lossy(), "sha256": sha(OLD_CMUX) } } },
        }))
        .unwrap();
    (dir, app, store)
}

#[test]
fn undo_after_app_update_clears_dangling_receipt_and_says_try_is_gone() {
    let (_dir, app, store) = setup_live_try();
    let global = GlobalArgs::default();

    // Before the update, the try is still active.
    let last = store.last().unwrap();
    assert_eq!(live_try_state(&app, &last).unwrap(), TryState::Active);

    // An update moves the app to 0d2c1da (even if the binary bytes stayed or changed).
    let plist = app.join("Contents/Info.plist");
    let updated_plist = fs::read_to_string(&plist).unwrap().replace(OLD_APP_COMMIT, NEW_APP_COMMIT);
    fs::write(&plist, updated_plist).unwrap();
    fs::write(app.join(live::BIN).join("cmux"), UPDATED_CMUX).unwrap();

    let TryState::Replaced { reason } = live_try_state(&app, &last).unwrap() else {
        panic!("expected Replaced after app update");
    };
    assert!(reason.contains(NEW_APP_COMMIT), "{reason}");
    assert!(reason.contains(OLD_APP_COMMIT), "{reason}");
    assert!(reason.contains("try is gone"), "{reason}");

    // Dry run reports replaced without clearing last.json.
    assert_eq!(undo_if_replaced(&global, &store, Some(&last), true), Some(0));
    assert_eq!(store.last().unwrap().get("action").and_then(|v| v.as_str()), Some("try"));

    // Real undo exits 0, leaves the updated app untouched, and clears the dangling try receipt.
    assert_eq!(undo(&global, &store, false), 0);
    assert_eq!(fs::read(app.join(live::BIN).join("cmux")).unwrap(), UPDATED_CMUX);
    let after = store.last().unwrap();
    assert_eq!(after.get("action").and_then(|v| v.as_str()), Some("undo"));
    assert_eq!(after.get("replaced").and_then(|v| v.as_bool()), Some(true));
    assert_eq!(after.get("active").and_then(|v| v.as_bool()), Some(false));

    // A second undo sees there is nothing active left to undo.
    assert_ne!(undo(&global, &store, false), 0);
}

#[test]
fn status_after_app_update_says_try_is_gone_and_clears_dangling_receipt() {
    let (_dir, app, store) = setup_live_try();
    let global = GlobalArgs::default();

    // Update replaces the binary while keeping the same Info.plist commit (e.g. daemon update).
    fs::write(app.join(live::BIN).join("cmux"), UPDATED_CMUX).unwrap();

    // `status` detects the try is gone, clears the dangling receipt, and exits 0.
    let last = store.last().unwrap();
    assert_eq!(status_if_replaced(&global, &store, &last), Some(0));
    let cleared = store.last().unwrap();
    assert_eq!(cleared.get("action").and_then(|v| v.as_str()), Some("replaced"));
    assert_eq!(cleared.get("replaced").and_then(|v| v.as_bool()), Some(true));
    assert_eq!(cleared.get("active").and_then(|v| v.as_bool()), Some(false));

    // Subsequent `status` and `undo` both exit 0 cleanly and report the try is gone.
    assert_eq!(status(&global, &store), 0);
    assert_eq!(undo(&global, &store, false), 0);
    assert_eq!(fs::read(app.join(live::BIN).join("cmux")).unwrap(), UPDATED_CMUX);
}
