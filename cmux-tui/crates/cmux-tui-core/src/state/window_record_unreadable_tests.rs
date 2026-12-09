//! test-category: guard why=one-window-record-row-that-could-not-be-read-failed-the-list-and-the-session-snapshot-for-every-window-2026-12-08
//!
//! One window record row that cannot be read does not fail the list of
//! records or the session snapshot: the row is left out and counted, and the
//! other records answer (`window_record_list.rs`). A read the registry
//! itself fails still fails the list. Driven through `cmux.protocol/2`
//! requests on an on-disk registry; the unreadable row is written into the
//! table as a file changed from outside the daemon would hold it.

use std::sync::Arc;

use serde_json::{Value, json};

use super::tests::{Session, read, send, snapshot};
use super::window_record_list::{self as list, is_of_the_row, unreadable_records};
use crate::mux::*;

const INSTALL: &str = "install_a";
/// Three rows in the table's order: the unreadable one stands between two
/// sound ones, so a list that stopped at it would lose the last.
const FIRST: &str = "win_a";
const UNREADABLE: &str = "win_b";
const LAST: &str = "win_c";

/// What makes the middle row unreadable.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Damage {
    /// Its record is text that is not JSON.
    NotJson,
    /// Its record is a blob, where the daemon writes text.
    RecordBlob,
    /// Its revision is text, where the daemon writes an integer.
    RevisionText,
    /// It is a sound record in parts, and one entry of its list is a blob.
    PartBlob,
}

const DAMAGES: [Damage; 4] =
    [Damage::NotJson, Damage::RecordBlob, Damage::RevisionText, Damage::PartBlob];

fn key(index: usize) -> String {
    format!("00000000-0000-4000-8000-{index:012x}")
}

fn id(window: &str) -> String {
    format!("{INSTALL}/{window}")
}

/// A record in parts: workspaces `keys` and one selected tab.
fn put_in_parts(mux: &Arc<Mux>, window: &str, keys: std::ops::Range<usize>) {
    let inserts = keys.map(|index| json!({"key": key(index), "before": null})).collect::<Vec<_>>();
    send(
        mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": window,
               "patch": {"set": {"id": window}, "workspace_keys": {"insert": inserts},
                         "selected_tabs": {"set": {"pane-1": "tab-1"}}}}),
        Some(&format!("put-{window}")),
    )
    .unwrap();
}

/// A registry of three window records, the middle one unreadable by `damage`.
fn open(session: &Session, damage: Damage) -> Arc<Mux> {
    let mux = session.open();
    put_in_parts(&mux, FIRST, 0..3);
    send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": LAST,
               "record": {"id": LAST, "workspace_keys": [key(5)], "selected_tabs": {}}}),
        Some("put-last"),
    )
    .unwrap();
    if damage == Damage::PartBlob {
        put_in_parts(&mux, UNREADABLE, 3..5);
    }
    let changed = mux
        .read_registry_state(move |connection| {
            let insert = |revision: &str, record: &str| {
                connection.execute(
                    &format!(
                        "INSERT INTO window_records(
                           install_id, window_id, owner, revision, record_json, updated_at_ms
                         ) VALUES(?1, ?2, ?1, {revision}, {record}, 0)"
                    ),
                    (INSTALL, UNREADABLE),
                )
            };
            Ok(match damage {
                Damage::NotJson => insert("3", r#"'{"id": "win_b", "workspace_keys": ['"#)?,
                Damage::RecordBlob => insert("3", "x'00ff'")?,
                Damage::RevisionText => insert("'three'", "'{}'")?,
                Damage::PartBlob => connection.execute(
                    "UPDATE window_record_parts SET value = x'00ff'
                     WHERE install_id = ?1 AND window_id = ?2 AND part = 'selected_tabs'",
                    (INSTALL, UNREADABLE),
                )?,
            })
        })
        .unwrap();
    assert_eq!(changed, 1, "{damage:?}: the unreadable row is in the table");
    mux
}

fn ids(records: &Value) -> Vec<String> {
    records
        .as_array()
        .unwrap_or_else(|| panic!("not a list: {records}"))
        .iter()
        .map(|record| record["id"].as_str().unwrap_or("?").to_string())
        .collect()
}

/// The two sound records, whole, in the table's order.
fn assert_the_others_answer(records: &Value, what: &str) {
    assert_eq!(ids(records), [id(FIRST), id(LAST)], "{what}: {records}");
    assert_eq!(
        records[0]["record"],
        json!({"id": FIRST, "workspace_keys": [key(0), key(1), key(2)],
               "selected_tabs": {"pane-1": "tab-1"}}),
        "{what}"
    );
    assert_eq!(records[1]["record"]["workspace_keys"], json!([key(5)]), "{what}");
}

/// What the list leaves out of this registry, by record id, and why.
fn left_out(mux: &Arc<Mux>) -> Vec<(String, String)> {
    mux.read_registry_state(|connection| {
        let (_, left) = list::read(connection)?;
        Ok(left.into_iter().map(|row| (row.id, format!("{:#}", row.error))).collect())
    })
    .unwrap()
}

/// `window_record.list` and the session snapshot: the two sound records
/// answer, as often as they are read, and the unreadable row is left out
/// and counted.
#[test]
fn the_list_and_the_session_snapshot_answer_the_other_records_beside_one_that_cannot_be_read() {
    for damage in DAMAGES {
        let session = Session::new("window-record-unreadable-list");
        let mux = open(&session, damage);
        let what = format!("{damage:?}");
        let before = unreadable_records();
        for _ in 0..2 {
            assert_the_others_answer(&read(&mux, "window_record.list", json!({})), &what);
        }
        // A client that starts from the session snapshot gets them too.
        assert_the_others_answer(&snapshot(&mux)["extra"]["state"]["window_records"], &what);
        // Counted at each of the three reads (other tests of this process count their own).
        assert!(unreadable_records() >= before + 3, "{what}: {before} -> {}", unreadable_records());
        // Of this registry, one row is left out: the unreadable one, by its id.
        let left = left_out(&mux);
        assert_eq!(left.len(), 1, "{what}: {left:?}");
        assert_eq!(left[0].0, id(UNREADABLE), "{what}: {left:?}");
        // The daemon serves on: a new record is put and listed.
        put_in_parts(&mux, "win_d", 6..7);
        let records = read(&mux, "window_record.list", json!({}));
        assert_eq!(ids(&records), [id(FIRST), id(LAST), id("win_d")], "{what}");
    }
}

/// A daemon that starts over a registry with the unreadable row starts, and
/// its list and session snapshot answer the other records: the start after a
/// stop without the quit, and the start of another build over the same file.
#[test]
fn a_daemon_that_starts_over_the_unreadable_row_starts_and_answers_the_other_records() {
    for damage in DAMAGES {
        let session = Session::new("window-record-unreadable-restart");
        let mux = open(&session, damage);
        let what = format!("{damage:?}");
        assert_the_others_answer(&read(&mux, "window_record.list", json!({})), &what);
        drop(mux);
        let mux = session.open();
        assert_the_others_answer(&read(&mux, "window_record.list", json!({})), &what);
        assert_the_others_answer(&snapshot(&mux)["extra"]["state"]["window_records"], &what);
        let left = left_out(&mux);
        assert_eq!(left.len(), 1, "{what}: {left:?}");
        assert_eq!(left[0].0, id(UNREADABLE), "{what}: {left:?}");
        // The daemon that started takes a change of a sound record.
        send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": FIRST,
                   "patch": {"selected_tabs": {"set": {"pane-2": "tab-2"}}}}),
            Some("after-the-start"),
        )
        .unwrap();
        let records = read(&mux, "window_record.list", json!({}));
        assert_eq!(ids(&records), [id(FIRST), id(LAST)], "{what}");
        assert_eq!(records[0]["record"]["selected_tabs"]["pane-2"], "tab-2", "{what}");
    }
}

/// A request for the unreadable record itself is refused, as before: a page
/// of it, a patch, a put of it whole and a delete. Only the list leaves it
/// out, and the daemon serves the other records after each refusal.
#[test]
fn a_request_for_the_unreadable_record_itself_is_refused_and_the_others_are_served() {
    for damage in [Damage::NotJson, Damage::RecordBlob, Damage::RevisionText] {
        let session = Session::new("window-record-unreadable-own");
        let mux = open(&session, damage);
        let what = format!("{damage:?}");
        let own = json!({"install_id": INSTALL, "window_id": UNREADABLE});
        let with = |name: &str, value: Value| {
            let mut params = own.clone();
            params[name] = value;
            params
        };
        let requests = [
            ("window_record.list", with("part", json!("workspace_keys")), None),
            ("window_record.put", with("patch", json!({"set": {"order": 1}})), Some("patch")),
            ("window_record.put", with("record", json!({"id": UNREADABLE})), Some("whole")),
            ("window_record.delete", own, Some("delete")),
        ];
        for (operation, params, key) in requests {
            let answer = send(&mux, operation, params.clone(), key);
            // Refused because the read of the row failed, not as a malformed request.
            let code = answer.as_ref().err().map(|error| error.code.as_str());
            assert_eq!(code, Some("operation.failed"), "{what}: {operation} {params}: {answer:?}");
            assert_the_others_answer(&read(&mux, "window_record.list", json!({})), &what);
        }
        assert_eq!(left_out(&mux).len(), 1, "{what}: the row is as it was");
    }
}

/// A read the registry fails is not a row that cannot be read: the list
/// fails, and no record is left out of an answer for it. Here the table of
/// the parts is gone, so the record in parts cannot be read at all.
#[test]
fn a_read_the_registry_fails_still_fails_the_list() {
    let session = Session::new("window-record-unreadable-registry");
    let mux = session.open();
    put_in_parts(&mux, FIRST, 0..3);
    mux.read_registry_state(|connection| {
        connection.execute("DROP TABLE window_record_parts", [])?;
        Ok(())
    })
    .unwrap();
    let answer = send(&mux, "window_record.list", json!({}), None);
    let code = answer.as_ref().err().map(|error| error.code.as_str());
    assert_eq!(code, Some("operation.failed"), "the table of the parts is gone: {answer:?}");
    let failed = mux.read_registry_state(|connection| Ok(list::read(connection).is_err())).unwrap();
    assert!(failed, "the read of the list fails: it leaves no row out");
}

/// Which errors are a row's: what is stored in it. Every SQLite error but
/// the conversion of a stored value is the registry's.
#[test]
fn an_error_is_of_the_row_when_it_is_about_what_the_row_holds() {
    use rusqlite::types::Type;
    let not_json = serde_json::from_str::<Value>("{").unwrap_err();
    let too_large = u64::try_from(-1_i64).unwrap_err();
    let rows: [anyhow::Error; 5] = [
        not_json.into(),
        too_large.into(),
        anyhow::anyhow!("window record: no field record in a value that is not a JSON object"),
        rusqlite::Error::InvalidColumnType(4, "record_json".into(), Type::Blob).into(),
        rusqlite::Error::IntegralValueOutOfRange(3, -1).into(),
    ];
    for error in rows {
        assert!(is_of_the_row(&error), "{error:#}");
    }
    let registry: [anyhow::Error; 3] = [
        rusqlite::Error::QueryReturnedNoRows.into(),
        rusqlite::Error::InvalidColumnIndex(9).into(),
        anyhow::Error::from(rusqlite::Error::ExecuteReturnedResults).context("reading the parts"),
    ];
    for error in registry {
        assert!(!is_of_the_row(&error), "{error:#}");
    }
}
