//! test-category: guard why=the-panic-ratchet-counted-index-expressions-on-a-window-records-snapshot-and-change-2026-12-08
//!
//! A window record's snapshot and the change of a patch are written by
//! checked access (`window_record_store::set_field`), and a stored record
//! that is not a JSON object (a damaged row: an array, a string) gets a
//! defined answer from each request that meets it. Nothing panics, and the
//! daemon serves the next request. Driven through `cmux.protocol/2`
//! requests on an on-disk registry.

use std::sync::Arc;

use serde_json::{Value, json};

use super::tests::{Session, changes_after, error_code, read, revision, send, snapshot};
use super::window_record_store::set_field;
use crate::mux::*;

const INSTALL: &str = "install_a";
const DAMAGED: &str = "win_damaged";
const SOUND: &str = "win_sound";
/// The revision of the damaged row.
const DAMAGED_REVISION: &str = "3";
/// What a damaged row holds as its record: JSON, but no object.
const DAMAGED_RECORDS: [&str; 2] = [r#"["not", "a", "record"]"#, r#""not a record""#];

fn key(index: usize) -> String {
    format!("00000000-0000-4000-8000-{index:012x}")
}

/// A registry with a sound record in parts (three workspaces) and, beside
/// it, the row of window `DAMAGED` that holds `record_json`.
fn open(session: &Session, record_json: &'static str) -> Arc<Mux> {
    let mux = session.open();
    let inserts =
        (0..3).map(|index| json!({"key": key(index), "before": null})).collect::<Vec<_>>();
    send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": SOUND,
               "patch": {"set": {"id": SOUND}, "workspace_keys": {"insert": inserts}}}),
        Some("sound"),
    )
    .unwrap();
    mux.read_registry_state(move |connection| {
        connection.execute(
            "INSERT INTO window_records(
               install_id, window_id, owner, revision, record_json, updated_at_ms
             ) VALUES(?1, ?2, ?1, ?3, ?4, 0)",
            (INSTALL, DAMAGED, DAMAGED_REVISION.parse::<i64>()?, record_json),
        )?;
        Ok(())
    })
    .unwrap();
    mux
}

fn listed(mux: &Arc<Mux>, window: &str) -> Value {
    let wanted = format!("{INSTALL}/{window}");
    read(mux, "window_record.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .find(|record| record["id"] == wanted.as_str())
        .cloned()
        .unwrap_or_else(|| panic!("no record {wanted}"))
}

fn page(mux: &Arc<Mux>, window: &str, part: &str) -> Value {
    read(
        mux,
        "window_record.list",
        json!({"install_id": INSTALL, "window_id": window, "part": part}),
    )
}

/// The daemon serves on: the sound record reads whole and by page.
fn assert_still_serving(mux: &Arc<Mux>, what: &str) {
    let keys = json!([key(0), key(1), key(2)]);
    assert_eq!(page(mux, SOUND, "workspace_keys")[0]["record"]["workspace_keys"], keys, "{what}");
    assert_eq!(listed(mux, SOUND)["record"]["workspace_keys"], keys, "{what}");
}

/// The checked write itself: a value that is not an object is an error, the
/// value stays as it was, and an object takes the field.
#[test]
fn set_field_refuses_a_value_that_is_not_an_object() {
    for mut value in [json!(["an", "array"]), json!("a string"), json!(7), Value::Null] {
        let before = value.clone();
        let error = set_field(&mut value, "record", json!({}))
            .expect_err("a value that is not an object takes no field");
        assert!(error.to_string().contains("not a JSON object"), "{error}");
        assert_eq!(value, before, "a refused write changes nothing");
    }
    let mut snapshot = json!({"id": "a/b", "record": ["damaged"]});
    set_field(&mut snapshot, "record", json!({"open": true})).unwrap();
    assert_eq!(snapshot, json!({"id": "a/b", "record": {"open": true}}));
}

/// `window_record.list {part}` (the write in `window_record_route.rs`): a
/// damaged record has no lists, so a page of it is empty, at its revision.
#[test]
fn a_page_of_a_damaged_record_is_empty_and_the_daemon_keeps_serving() {
    for record_json in DAMAGED_RECORDS {
        let session = Session::new("window-record-damaged-page");
        let mux = open(&session, record_json);
        for (part, empty) in [("workspace_keys", json!([])), ("selected_tabs", json!({}))] {
            let answer = page(&mux, DAMAGED, part);
            assert_eq!(answer.as_array().map(Vec::len), Some(1), "{record_json} {part}: {answer}");
            assert_eq!(answer[0]["id"], format!("{INSTALL}/{DAMAGED}"), "{record_json} {part}");
            assert_eq!(answer[0]["revision"], DAMAGED_REVISION, "{record_json} {part}");
            assert_eq!(
                answer[0]["record"],
                json!({part: empty, "parts_next": null}),
                "{record_json} {part}"
            );
        }
        // A part no record has is the request's error, for this row too.
        let unknown = send(
            &mux,
            "window_record.list",
            json!({"install_id": INSTALL, "window_id": DAMAGED, "part": "no_such_part"}),
            None,
        );
        assert!(unknown.is_err(), "{record_json}: {unknown:?}");
        assert_still_serving(&mux, record_json);
    }
}

/// `window_record.list` and the session snapshot (the write in
/// `window_record_store.rs`): every record is answered, the damaged one as
/// it is stored, as often as it is read.
#[test]
fn the_list_answers_every_record_beside_a_damaged_one() {
    for record_json in DAMAGED_RECORDS {
        let session = Session::new("window-record-damaged-list");
        let mux = open(&session, record_json);
        let stored = serde_json::from_str::<Value>(record_json).unwrap();
        for _ in 0..2 {
            let records = read(&mux, "window_record.list", json!({}));
            assert_eq!(records.as_array().map(Vec::len), Some(2), "{record_json}: {records}");
            let damaged = listed(&mux, DAMAGED);
            assert_eq!(damaged["record"], stored, "{record_json}");
            assert_eq!(damaged["revision"], DAMAGED_REVISION, "{record_json}");
            assert_eq!(
                listed(&mux, SOUND)["record"],
                json!({"id": SOUND, "workspace_keys": [key(0), key(1), key(2)],
                       "selected_tabs": {}}),
                "{record_json}"
            );
        }
        // A client that starts from the session snapshot gets both too.
        let records = snapshot(&mux)["extra"]["state"]["window_records"].clone();
        assert_eq!(records.as_array().map(Vec::len), Some(2), "{record_json}: {records}");
        assert_still_serving(&mux, record_json);
    }
}

/// `window_record.put {patch}` (the write of the change in
/// `window_record_patch.rs`): a patch at the row's revision writes the
/// record's head over a damaged record, and its change holds the patch.
#[test]
fn a_patch_of_a_damaged_record_writes_a_head_over_it_and_its_change_holds_the_patch() {
    for record_json in DAMAGED_RECORDS {
        let session = Session::new("window-record-damaged-patch");
        let mux = open(&session, record_json);
        let id = format!("{INSTALL}/{DAMAGED}");
        // Another revision than the row's is a conflict, as for any record.
        let stale = send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": DAMAGED, "expected_revision": "0",
                   "patch": {"set": {"order": 1}}}),
            Some("stale"),
        );
        assert_eq!(error_code(stale), "revision.conflict", "{record_json}");
        assert_eq!(
            listed(&mux, DAMAGED)["record"],
            serde_json::from_str::<Value>(record_json).unwrap(),
            "{record_json}: a refused patch writes nothing"
        );

        let before = revision(&mux);
        let patch = json!({
            "set": {"id": DAMAGED, "order": 1},
            "workspace_keys": {"insert": [{"key": key(7), "before": null}]},
        });
        let answer = send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": DAMAGED,
                   "expected_revision": DAMAGED_REVISION, "patch": patch}),
            Some("repair"),
        )
        .unwrap_or_else(|error| panic!("{record_json}: the patch must be accepted: {error:?}"));
        assert_eq!(answer["value"]["revision"], "4", "{record_json}");
        assert_eq!(answer["value"]["id"], id.as_str(), "{record_json}");
        assert_eq!(
            listed(&mux, DAMAGED)["record"],
            json!({"id": DAMAGED, "order": 1, "workspace_keys": [key(7)], "selected_tabs": {}}),
            "{record_json}"
        );
        let change = changes_after(&mux, before)
            .into_iter()
            .find(|change| {
                change["kind"] == "state_upsert"
                    && change["resource"] == "window_record"
                    && change["id"] == id.as_str()
            })
            .unwrap_or_else(|| panic!("{record_json}: no change of {id}"));
        assert_eq!(change["patch"], patch, "{record_json}");
        assert_eq!(change["value"]["revision"], "4", "{record_json}");

        // The sound record takes a patch after it, and reads.
        let sound = send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": SOUND, "expected_revision": "1",
                   "patch": {"set": {"order": 2}}}),
            Some("sound-after"),
        )
        .unwrap_or_else(|error| panic!("{record_json}: the daemon must serve on: {error:?}"));
        assert_eq!(sound["value"]["revision"], "2", "{record_json}");
        assert_still_serving(&mux, record_json);
    }
}
