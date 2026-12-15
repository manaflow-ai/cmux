//! The size a window record may have (`window_record_store::MAX_RECORD_BYTES`),
//! driven through `cmux.protocol/2` requests on an on-disk registry.
//!
//! test-category: guard why=a window of 1,451 workspaces had a record of
//! 65,389 bytes, past the 64 KiB the bound was; every put of it was refused
//! as `validation.invalid`, the stored record stayed at its last accepted
//! state, and the app sent the refused record again on each save (6 of 12
//! puts in ten minutes, 2026-12-06).

use serde_json::json;

use super::tests::{Session, read, revision, send, snapshot};
use crate::mux::*;
use crate::state::prelude::*;
use crate::state::window_record_store::MAX_RECORD_BYTES;
use crate::workspace_registry::new_uuid_v4;

const INSTALL: &str = "mac-install";
const WINDOW: &str = "win_1";
/// The bound before: a record of the measured window was 101 bytes past it.
const OLD_MAX_RECORD_BYTES: usize = 64 * 1024;

/// A public id as the app writes it: `prefix_` and 32 hex digits.
fn public_id(prefix: &str) -> String {
    format!("{prefix}_{}", new_uuid_v4().replace('-', ""))
}

/// The record the app's mirror puts for a window that lists `keys`, shows
/// `keys[selected]` and remembers the selected tab of `panes`.
fn window_record(keys: &[String], selected: usize, panes: &[(String, String)]) -> Value {
    let selected_tabs = panes
        .iter()
        .map(|(pane, tab)| (pane.clone(), json!(tab)))
        .collect::<serde_json::Map<String, Value>>();
    json!({
        "id": WINDOW,
        "open": true,
        "order": 0,
        "workspace_key": keys[selected],
        "workspace_keys": keys,
        "selected_tabs": selected_tabs,
        "focused_pane": panes[selected % panes.len()].0,
        "screen_id": public_id("screen"),
    })
}

fn put(mux: &Arc<Mux>, key: &str, record: &Value) -> Result<Value, ResourceError> {
    send(
        mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "record": record}),
        Some(key),
    )
}

fn stored(mux: &Arc<Mux>) -> Vec<Value> {
    read(mux, "window_record.list", json!({})).as_array().unwrap().clone()
}

/// A record of exactly `bytes` serialized bytes.
fn padded_record(bytes: usize) -> Value {
    let envelope = serde_json::to_string(&json!({"pad": ""})).unwrap().len();
    let record = json!({"pad": "x".repeat(bytes - envelope)});
    assert_eq!(serde_json::to_string(&record).unwrap().len(), bytes);
    record
}

/// A window of 5,000 workspaces saves, a selection change in it saves, and
/// a daemon that starts again on the same registry has the record.
#[test]
fn a_window_of_5000_workspaces_saves_and_is_restored() {
    const WORKSPACES: usize = 5_000;
    // The measured window remembered a selected tab for 98 panes of 1,451
    // workspaces; the same share of 5,000.
    const PANES: usize = 338;
    let session = Session::new("window-record-5000");
    let mux = session.open();
    let keys = (0..WORKSPACES).map(|_| new_uuid_v4()).collect::<Vec<_>>();
    let panes = (0..PANES).map(|_| (public_id("pane"), public_id("tab"))).collect::<Vec<_>>();

    let first = window_record(&keys, 0, &panes);
    let bytes = serde_json::to_string(&first).unwrap().len();
    println!("window_record_limit: workspaces={WORKSPACES} panes={PANES} record_bytes={bytes}");
    assert!(
        bytes > OLD_MAX_RECORD_BYTES,
        "the record must be past the old bound to prove anything: {bytes} bytes"
    );
    let saved = put(&mux, "put-1", &first)
        .unwrap_or_else(|error| panic!("a window of {WORKSPACES} workspaces must save: {error:?}"));
    assert_eq!(saved["value"]["revision"], "1");

    // A workspace switch: the app puts the whole record again.
    let second = window_record(&keys, WORKSPACES - 1, &panes);
    let saved = put(&mux, "put-2", &second)
        .unwrap_or_else(|error| panic!("a selection change must save: {error:?}"));
    assert_eq!(saved["value"]["revision"], "2");
    assert_eq!(saved["value"]["record"], second);
    drop(mux);

    let mux = session.open();
    let records = stored(&mux);
    assert_eq!(records.len(), 1);
    assert_eq!(records[0]["id"], format!("{INSTALL}/{WINDOW}"));
    assert_eq!(records[0]["revision"], "2");
    assert_eq!(records[0]["record"], second);
    assert_eq!(records[0]["record"]["workspace_keys"].as_array().unwrap().len(), WORKSPACES);
    // A client that starts from the session snapshot has it too.
    assert_eq!(snapshot(&mux)["extra"]["state"]["window_records"][0]["record"], second);
}

/// A record past the bound is refused whole with a typed error that names
/// its size and the limit, as often as it is put, and the stored record and
/// the session's revision stay as they were. A record of exactly the bound
/// saves.
#[test]
fn a_record_past_the_limit_is_refused_with_its_size_and_the_stored_one_stays() {
    let session = Session::new("window-record-limit");
    let mux = session.open();
    let kept = json!({"id": WINDOW, "open": true, "workspace_keys": [new_uuid_v4()]});
    put(&mux, "put-kept", &kept).unwrap();
    let before = (revision(&mux), stored(&mux));

    let too_large = padded_record(MAX_RECORD_BYTES + 1);
    for key in ["put-large-1", "put-large-2"] {
        let error =
            put(&mux, key, &too_large).expect_err("a record past the bound must be refused");
        assert_eq!(error.code, "operation.failed", "{error:?}");
        assert!(!error.retryable, "{error:?}");
        assert_eq!(error.details["operation"], "window_record.put", "{error:?}");
        assert_eq!(
            error.details["extra"],
            json!({
                "reason_code": "record_too_large",
                "bytes": MAX_RECORD_BYTES + 1,
                "limit": MAX_RECORD_BYTES,
            }),
            "{error:?}"
        );
        assert_eq!((revision(&mux), stored(&mux)), before, "a refused put must write nothing");
    }

    let largest = padded_record(MAX_RECORD_BYTES);
    let saved = put(&mux, "put-largest", &largest)
        .unwrap_or_else(|error| panic!("a record of exactly the bound must save: {error:?}"));
    assert_eq!(saved["value"]["revision"], "2");
    assert_eq!(stored(&mux)[0]["record"], largest);
}
