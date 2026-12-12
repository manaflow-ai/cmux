//! test-category: guard why=a-window-record-of-1475-workspaces-passed-64KiB-and-its-puts-were-refused-2026-12-07
//!
//! A window record is written by patches, and its lists have no size limit
//! (`window_record_patch.rs`, `window_record_parts.rs`).
//!
//! The record was put whole on each change and had a 64 KiB limit: on one
//! Mac (2026-12-07) a window of 1,451 workspaces had a record of 65,389
//! bytes, 147 bytes from the refusal of each put after it. The limit of a
//! whole record is 1 MiB since, and a whole put still writes all of it. The tests run a
//! real `Mux` on an on-disk registry and measure, for a window of 96, 1,500
//! and 15,000 workspaces: that each write is accepted, the subjects of a
//! change's journal record, and the bytes it appends to the write-ahead
//! log. Counts and bytes; the times are printed, not judged.

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Instant;

use serde_json::{Value, json};

use super::tests::{Session, error_code, read, send};
use super::window_record_parts as parts;
use super::window_record_store::MAX_RECORD_BYTES;
use crate::mux::*;
use crate::state::prelude::ResourceError;

/// The limit of a whole record before it was 1 MiB.
const OLD_LIMIT_BYTES: usize = 64 * 1024;
pub(super) const INSTALL: &str = "install_a";
pub(super) const WINDOW: &str = "win_1";
/// Entries of one write that fills a list.
const CHUNK: usize = 500;
/// Changes measured at each size.
pub(super) const CHANGES: usize = 8;
/// Workspaces put at one place of the list, to use up its gap more than once.
const SAME_PLACE: usize = 80;
/// Write-ahead log bytes a change may cost more at one size than at
/// another: 12 pages (the rows' b-trees are one level deeper in a larger
/// list, and a page of them splits now and then).
pub(super) const WAL_SLACK_BYTES: u64 = 12 * 4096;

pub(super) fn key(index: usize) -> String {
    format!("00000000-0000-4000-8000-{index:012x}")
}

pub(super) fn id(prefix: &str, index: usize) -> String {
    format!("{prefix}_{index:032x}")
}

pub(super) fn patch(mux: &Arc<Mux>, window: &str, name: &str, patch: Value) -> Value {
    send(
        mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": window, "patch": patch}),
        Some(name),
    )
    .unwrap_or_else(|error| panic!("patch {name} failed: {error:?}"))
}

pub(super) fn wal_bytes(mux: &Mux) -> u64 {
    mux.write_path_stats().registry_wal_frame_bytes
}

/// The subjects of the newest journal record, and the rows the subject
/// index holds for it.
pub(super) fn last_subjects(mux: &Mux) -> (BTreeSet<String>, usize) {
    mux.read_registry_state(|connection| {
        let (sequence, subjects): (i64, String) = connection.query_row(
            "SELECT sequence, subjects_json FROM session_journal ORDER BY sequence DESC LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let indexed: i64 = connection.query_row(
            "SELECT COUNT(*) FROM journal_subject_index WHERE sequence = ?1",
            [sequence],
            |row| row.get(0),
        )?;
        let subjects = serde_json::from_str::<Vec<Value>>(&subjects)?
            .iter()
            .filter_map(|subject| subject["id"].as_str().map(str::to_string))
            .collect();
        Ok((subjects, usize::try_from(indexed)?))
    })
    .unwrap()
}

/// Every key of a part, read a page at a time.
pub(super) fn paged(mux: &Arc<Mux>, window: &str, part: &str) -> Vec<String> {
    let mut keys = Vec::new();
    let mut after = None::<String>;
    loop {
        let mut params =
            json!({"install_id": INSTALL, "window_id": window, "part": part, "limit": 1000});
        if let Some(after) = &after {
            params["after"] = json!(after);
        }
        let page = read(mux, "window_record.list", params);
        let record = &page[0]["record"];
        match &record[part] {
            Value::Array(page) => {
                keys.extend(page.iter().filter_map(Value::as_str).map(str::to_string));
            }
            Value::Object(page) => keys.extend(page.keys().cloned()),
            other => panic!("page of {part}: {other}"),
        }
        match record["parts_next"].as_str() {
            Some(next) => after = Some(next.to_string()),
            None => return keys,
        }
    }
}

pub(super) fn listed(mux: &Arc<Mux>, window: &str) -> Value {
    let wanted = format!("{INSTALL}/{window}");
    read(mux, "window_record.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .find(|record| record["id"] == wanted.as_str())
        .cloned()
        .unwrap_or_else(|| panic!("no record {wanted}"))
}

/// What the changes of a window of one size cost.
struct Measured {
    workspaces: usize,
    /// The most a write that fills the lists appended to the log, and took.
    fill_wal_bytes: u64,
    fill_ms: u128,
    /// Subjects and log bytes of a change that selects a tab and moves the focus.
    switch_subjects: usize,
    switch_wal_bytes: u64,
    /// Log bytes of a change that lists one more workspace, first in the list.
    add_wal_bytes: u64,
    /// The same, each new workspace before one entry: the list's gap there
    /// is used up and opened again.
    same_place_wal_bytes: u64,
    remove_wal_bytes: u64,
}

fn measure(workspaces: usize) -> Measured {
    let session = Session::new("window-record-patch-cost");
    let mux = session.open();
    mux.stop_journal_maintenance();
    // One pane in ten workspaces keeps a selected tab, as on the measured Mac.
    let panes = workspaces.div_ceil(10);
    patch(&mux, WINDOW, "head", json!({"set": {"id": WINDOW, "open": true, "order": 0}}));
    let (mut fill_wal_bytes, mut fill_ms) = (0_u64, 0_u128);
    for (chunk, start) in (0..workspaces).step_by(CHUNK).enumerate() {
        let end = (start + CHUNK).min(workspaces);
        let inserts = (start..end)
            .map(|index| json!({"key": key(index), "before": null}))
            .collect::<Vec<_>>();
        let tabs = (start..end)
            .filter(|index| index % 10 == 0)
            .map(|index| (id("pane", index), json!(id("tab", index))))
            .collect::<serde_json::Map<_, _>>();
        let (before, started) = (wal_bytes(&mux), Instant::now());
        patch(
            &mux,
            WINDOW,
            &format!("fill-{chunk}"),
            json!({"workspace_keys": {"insert": inserts}, "selected_tabs": {"set": tabs}}),
        );
        fill_ms = fill_ms.max(started.elapsed().as_millis());
        fill_wal_bytes = fill_wal_bytes.max(wal_bytes(&mux) - before);
    }
    assert_eq!(paged(&mux, WINDOW, "workspace_keys").len(), workspaces);
    assert_eq!(paged(&mux, WINDOW, "selected_tabs").len(), panes);

    // A change selects another tab in a pane and moves the focus to it.
    let before = wal_bytes(&mux);
    let mut switch_subjects = 0;
    for change in 0..CHANGES {
        let pane = id("pane", change * 10);
        patch(
            &mux,
            WINDOW,
            &format!("switch-{change}"),
            json!({
                "set": {"focused_pane": pane, "screen_id": id("screen", change),
                        "workspace_key": key(change)},
                "selected_tabs": {"set": {pane.clone(): id("tab", 1_000_000 + change)}},
            }),
        );
        let (subjects, indexed) = last_subjects(&mux);
        assert_eq!(indexed, subjects.len(), "one index row for each subject");
        // The session; the pane, screen and tab the change states; the tab
        // it replaced; from the second change on, the pane and the screen
        // that lose the focus.
        let expected = if change == 0 { 5 } else { 7 };
        assert_eq!(
            subjects.len(),
            expected,
            "change {change} of a window of {workspaces} workspaces names {subjects:?}"
        );
        switch_subjects = switch_subjects.max(subjects.len());
    }
    let changes = u64::try_from(CHANGES).unwrap();
    let switch_wal_bytes = (wal_bytes(&mux) - before) / changes;

    // A change lists one more workspace, first in the list.
    let before = wal_bytes(&mux);
    let mut first = key(0);
    for change in 0..CHANGES {
        let added = key(2_000_000 + change);
        patch(
            &mux,
            WINDOW,
            &format!("add-{change}"),
            json!({"workspace_keys": {"insert": [{"key": added, "before": first}]}}),
        );
        first = added;
    }
    let add_wal_bytes = (wal_bytes(&mux) - before) / changes;

    // Each new workspace goes before the same entry.
    let before = wal_bytes(&mux);
    for change in 0..SAME_PLACE {
        patch(
            &mux,
            WINDOW,
            &format!("same-place-{change}"),
            json!({"workspace_keys": {"insert": [{"key": key(3_000_000 + change), "before": key(1)}]}}),
        );
    }
    let same_place_wal_bytes = (wal_bytes(&mux) - before) / u64::try_from(SAME_PLACE).unwrap();
    let keys = paged(&mux, WINDOW, "workspace_keys");
    assert_eq!(keys.len(), workspaces + CHANGES + SAME_PLACE);
    // The newest first-in-list workspace leads; the ones put before `key(1)`
    // follow `key(0)` in the order they came.
    assert_eq!(keys[0], key(2_000_000 + CHANGES - 1));
    let at = keys.iter().position(|listed| *listed == key(0)).unwrap();
    for change in 0..SAME_PLACE {
        assert_eq!(keys[at + 1 + change], key(3_000_000 + change));
    }
    assert_eq!(keys[at + 1 + SAME_PLACE], key(1));

    let before = wal_bytes(&mux);
    for change in 0..CHANGES {
        patch(
            &mux,
            WINDOW,
            &format!("remove-{change}"),
            json!({"workspace_keys": {"remove": [key(3_000_000 + change)]}}),
        );
    }
    let remove_wal_bytes = (wal_bytes(&mux) - before) / changes;
    mux.shutdown();
    Measured {
        workspaces,
        fill_wal_bytes,
        fill_ms,
        switch_subjects,
        switch_wal_bytes,
        add_wal_bytes,
        same_place_wal_bytes,
        remove_wal_bytes,
    }
}

#[test]
fn a_change_of_a_window_costs_the_same_at_96_1500_and_15000_workspaces() {
    let sizes = [96, 1_500, 15_000].map(measure);
    for measured in &sizes {
        println!(
            "window_record_patch_cost: workspaces={} switch_subjects={} switch_wal_bytes={} \
             add_wal_bytes={} same_place_wal_bytes={} remove_wal_bytes={} fill_chunk_wal_bytes={} \
             fill_chunk_ms={}",
            measured.workspaces,
            measured.switch_subjects,
            measured.switch_wal_bytes,
            measured.add_wal_bytes,
            measured.same_place_wal_bytes,
            measured.remove_wal_bytes,
            measured.fill_wal_bytes,
            measured.fill_ms,
        );
    }
    let small = &sizes[0];
    let mut failures = Vec::new();
    for measured in &sizes[1..] {
        if measured.switch_subjects != small.switch_subjects {
            failures.push(format!(
                "a change names {} subjects at {} workspaces and {} at {}",
                measured.switch_subjects,
                measured.workspaces,
                small.switch_subjects,
                small.workspaces
            ));
        }
        for (what, bytes, at_small) in [
            ("selects a tab", measured.switch_wal_bytes, small.switch_wal_bytes),
            ("lists a workspace first", measured.add_wal_bytes, small.add_wal_bytes),
            (
                "lists a workspace at one place",
                measured.same_place_wal_bytes,
                small.same_place_wal_bytes,
            ),
            ("removes a workspace", measured.remove_wal_bytes, small.remove_wal_bytes),
        ] {
            if bytes > at_small + WAL_SLACK_BYTES {
                failures.push(format!(
                    "a change that {what} appends {bytes} bytes to the write-ahead log at {} \
                     workspaces against {at_small} at {}",
                    measured.workspaces, small.workspaces
                ));
            }
        }
    }
    // A write that fills a list (a first write, or one after a conflict) is
    // sent in chunks, and a chunk writes a bounded amount at any size.
    let chunk_bound = 12 * u64::try_from(OLD_LIMIT_BYTES).unwrap();
    for measured in &sizes {
        if measured.fill_wal_bytes > chunk_bound {
            failures.push(format!(
                "a chunk of {CHUNK} entries appends {} bytes at {} workspaces, over {chunk_bound}",
                measured.fill_wal_bytes, measured.workspaces
            ));
        }
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// A whole record of `workspaces` workspaces, as an app without patches puts it.
pub(super) fn whole_record(workspaces: usize) -> Value {
    let tabs = (0..workspaces)
        .filter(|index| index % 10 == 0)
        .map(|index| (id("pane", index), json!(id("tab", index))))
        .collect::<serde_json::Map<_, _>>();
    json!({
        "id": WINDOW,
        "open": true,
        "order": 0,
        "workspace_key": key(0),
        "workspace_keys": (0..workspaces).map(key).collect::<Vec<_>>(),
        "selected_tabs": tabs,
        "focused_pane": id("pane", 0),
    })
}

pub(super) fn put_whole(
    mux: &Arc<Mux>,
    name: &str,
    record: &Value,
) -> Result<Value, ResourceError> {
    send(
        mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "record": record}),
        Some(name),
    )
}

#[test]
fn a_whole_put_over_the_limit_is_refused_and_a_patch_of_that_window_is_not() {
    let session = Session::new("window-record-patch-limit");
    let mux = session.open();
    const WORKSPACES: usize = 30_000;
    let whole = whole_record(WORKSPACES);
    assert!(serde_json::to_string(&whole).unwrap().len() > MAX_RECORD_BYTES);
    assert_eq!(error_code(put_whole(&mux, "whole", &whole)), "operation.failed");
    // The same window, stated by patches: accepted, each of its workspaces kept.
    patch(&mux, WINDOW, "head", json!({"set": {"id": WINDOW, "open": true}}));
    for (chunk, start) in (0..WORKSPACES).step_by(CHUNK).enumerate() {
        let inserts = (start..start + CHUNK)
            .map(|index| json!({"key": key(index), "before": null}))
            .collect::<Vec<_>>();
        patch(
            &mux,
            WINDOW,
            &format!("fill-{chunk}"),
            json!({"workspace_keys": {"insert": inserts}}),
        );
    }
    assert_eq!(paged(&mux, WINDOW, "workspace_keys"), (0..WORKSPACES).map(key).collect::<Vec<_>>());
    // A reader of whole records gets the head and how much it leaves out.
    let record = listed(&mux, WINDOW);
    assert_eq!(record["record"]["parts_omitted"]["workspace_keys"], WORKSPACES);
    assert!(record["record"].get("workspace_keys").is_none());
    assert_eq!(record["record"]["parts_omitted"]["selected_tabs"], Value::Null);
    assert!(serde_json::to_string(&record).unwrap().len() < 1024);
}

#[test]
fn the_first_patch_of_a_whole_record_moves_its_lists_to_parts_once() {
    let session = Session::new("window-record-patch-convert");
    let mux = session.open();
    mux.stop_journal_maintenance();
    // The largest whole record a daemon with the 64 KiB limit stored.
    let mut workspaces = 1_500;
    let whole = loop {
        let whole = whole_record(workspaces);
        if serde_json::to_string(&whole).unwrap().len() <= OLD_LIMIT_BYTES {
            break whole;
        }
        workspaces -= 10;
    };
    put_whole(&mux, "whole", &whole).unwrap();
    // A whole record pages as a record in parts does.
    assert_eq!(paged(&mux, WINDOW, "workspace_keys"), (0..workspaces).map(key).collect::<Vec<_>>());
    let (before, started) = (wal_bytes(&mux), Instant::now());
    let answer = patch(&mux, WINDOW, "first", json!({"set": {"order": 1}}));
    let (convert_ms, convert_wal) = (started.elapsed().as_millis(), wal_bytes(&mux) - before);
    assert_eq!(answer["value"]["revision"], "2");
    assert_eq!(answer["value"]["record"]["parts"], 1);
    assert!(answer["value"]["record"].get("workspace_keys").is_none());
    let before = wal_bytes(&mux);
    patch(&mux, WINDOW, "second", json!({"set": {"order": 2}}));
    let second_wal = wal_bytes(&mux) - before;
    println!(
        "window_record_patch_convert: workspaces={workspaces} convert_wal_bytes={convert_wal} \
         convert_ms={convert_ms} next_patch_wal_bytes={second_wal}"
    );
    // The lists are what the whole record held, in its order.
    assert_eq!(paged(&mux, WINDOW, "workspace_keys"), (0..workspaces).map(key).collect::<Vec<_>>());
    let record = listed(&mux, WINDOW);
    assert_eq!(record["record"]["workspace_keys"], whole["workspace_keys"]);
    assert_eq!(record["record"]["selected_tabs"], whole["selected_tabs"]);
    assert_eq!(record["record"]["order"], 2);
    // The move is one write in proportion to the record (its rows and their
    // two indexes), and it happens once.
    let bound = 12 * u64::try_from(OLD_LIMIT_BYTES).unwrap();
    assert!(convert_wal <= bound, "the move appended {convert_wal} bytes, over {bound}");
    assert!(second_wal * 4 < convert_wal, "the patch after the move wrote {second_wal} bytes");
}

#[test]
fn a_patch_over_its_limits_is_refused_with_what_to_do() {
    let session = Session::new("window-record-patch-caps");
    let mux = session.open();
    let inserts = (0..=parts::MAX_PATCH_OPERATIONS)
        .map(|index| json!({"key": key(index), "before": null}))
        .collect::<Vec<_>>();
    let refused = send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW,
               "patch": {"workspace_keys": {"insert": inserts}}}),
        Some("too-many"),
    )
    .expect_err("a patch of 1025 operations is refused");
    assert_eq!(refused.code, "validation.invalid");
    assert!(refused.message.contains("send it in several"), "{}", refused.message);
    for (name, bad) in [
        ("set-part", json!({"set": {"workspace_keys": []}})),
        ("set-marker", json!({"set": {"parts": 2}})),
        ("unknown", json!({"tabs": {}})),
        ("map-insert", json!({"selected_tabs": {"insert": []}})),
        ("before-number", json!({"workspace_keys": {"insert": [{"key": "a", "before": 7}]}})),
        // A map the record does not keep as a part (`focused_panes` and `workspace_machines` are parts
        // since `window-record-patch-v2`: window_record_paged_parts_tests.rs).
        ("other-list", json!({"collapsed_groups": {"set": {"a": "b"}}})),
        ("no-before", json!({"workspace_keys": {"insert": [{"key": "a", "before": "missing"}]}})),
    ] {
        let result = send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": WINDOW, "patch": bad}),
            Some(name),
        );
        assert_eq!(error_code(result), "validation.invalid", "{name}");
    }
    // Nothing was written by a refused patch.
    assert_eq!(read(&mux, "window_record.list", json!({})), json!([]));
    assert_eq!(
        error_code(put_whole(&mux, "marker", &json!({"id": WINDOW, "parts": 1}))),
        "validation.invalid"
    );
}

#[test]
fn a_patch_is_a_compare_and_swap_and_an_equal_one_writes_nothing() {
    let session = Session::new("window-record-patch-cas");
    let mux = session.open();
    let first = patch(
        &mux,
        WINDOW,
        "first",
        json!({"set": {"id": WINDOW},
        "selected_tabs": {"set": {id("pane", 1): id("tab", 1)}},
        "workspace_keys": {"insert": [{"key": key(1), "before": null}]}}),
    );
    assert_eq!(first["value"]["revision"], "1");
    let stale = send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "expected_revision": "7",
               "patch": {"set": {"order": 1}}}),
        Some("stale"),
    );
    assert_eq!(error_code(stale), "revision.conflict");
    // What the record already says: no revision, no journal record.
    let journal = last_subjects(&mux);
    let equal = patch(
        &mux,
        WINDOW,
        "equal",
        json!({"set": {"id": WINDOW},
        "selected_tabs": {"set": {id("pane", 1): id("tab", 1)}},
        "workspace_keys": {"insert": [{"key": key(1), "before": null}]}}),
    );
    assert_eq!(equal["value"]["revision"], "1");
    assert_eq!(last_subjects(&mux), journal);
    // A retry of a patch under its key answers what the patch answered.
    let again = patch(
        &mux,
        WINDOW,
        "first",
        json!({"set": {"id": WINDOW},
        "selected_tabs": {"set": {id("pane", 1): id("tab", 1)}},
        "workspace_keys": {"insert": [{"key": key(1), "before": null}]}}),
    );
    assert_eq!(again["value"]["revision"], "1");
    assert_eq!(again["value"]["record"], first["value"]["record"]);
}

#[test]
fn an_older_daemon_reads_the_whole_record_this_one_leaves_at_shutdown() {
    let session = Session::new("window-record-patch-rollback");
    let mux = session.open();
    put_whole(&mux, "whole", &whole_record(40)).unwrap();
    patch(
        &mux,
        WINDOW,
        "patch",
        json!({
            "set": {"focused_pane": id("pane", 10)},
            "workspace_keys": {"insert": [{"key": key(900), "before": key(0)}], "remove": [key(39)]},
            "selected_tabs": {"set": {id("pane", 10): id("tab", 77)}},
        }),
    );
    // A second window over the limit: it has no whole form.
    patch(&mux, "win_big", "big-head", json!({"set": {"id": "win_big"}}));
    const BIG_CHUNKS: usize = 60;
    for chunk in 0..BIG_CHUNKS {
        let inserts = (0..CHUNK)
            .map(|index| json!({"key": key(chunk * CHUNK + index), "before": null}))
            .collect::<Vec<_>>();
        patch(
            &mux,
            "win_big",
            &format!("big-{chunk}"),
            json!({"workspace_keys": {"insert": inserts}}),
        );
    }
    let stored = |mux: &Arc<Mux>, window: &'static str| -> Value {
        mux.read_registry_state(move |connection| {
            let json: String = connection.query_row(
                "SELECT record_json FROM window_records WHERE window_id = ?1",
                [window],
                |row| row.get(0),
            )?;
            Ok(serde_json::from_str(&json)?)
        })
        .unwrap()
    };
    // While the daemon runs, the row is the head alone.
    assert!(stored(&mux, WINDOW).get("workspace_keys").is_none());
    mux.shutdown();
    drop(mux);

    // What a daemon without parts reads: the row. It holds the lists whole.
    let mux = session.open();
    let row = stored(&mux, WINDOW);
    let mut expected_keys = vec![key(900)];
    expected_keys.extend((0..39).map(key));
    assert_eq!(row["workspace_keys"], json!(expected_keys));
    assert_eq!(row["selected_tabs"][id("pane", 10)], id("tab", 77));
    assert_eq!(row["focused_pane"], id("pane", 10));
    assert!(serde_json::to_string(&row).unwrap().len() <= MAX_RECORD_BYTES);
    // The window over the limit keeps its head; its lists stay in the parts.
    assert!(stored(&mux, "win_big").get("workspace_keys").is_none());
    assert_eq!(paged(&mux, "win_big", "workspace_keys").len(), BIG_CHUNKS * CHUNK);

    // This daemon reads the parts, and its next patch drops the copy.
    assert_eq!(listed(&mux, WINDOW)["record"]["workspace_keys"], json!(expected_keys));
    patch(&mux, WINDOW, "after", json!({"workspace_keys": {"remove": [key(900)]}}));
    assert!(stored(&mux, WINDOW).get("workspace_keys").is_none());
    assert_eq!(
        listed(&mux, WINDOW)["record"]["workspace_keys"],
        json!((0..39).map(key).collect::<Vec<_>>())
    );

    // An app without patches puts the record whole again: the parts go.
    put_whole(&mux, "whole-again", &whole_record(3)).unwrap();
    assert_eq!(listed(&mux, WINDOW)["record"], whole_record(3));
    let rows: i64 = mux
        .read_registry_state(|connection| {
            Ok(connection.query_row(
                "SELECT COUNT(*) FROM window_record_parts WHERE window_id = ?1",
                [WINDOW],
                |row| row.get(0),
            )?)
        })
        .unwrap();
    assert_eq!(rows, 0);
    send(
        &mux,
        "window_record.delete",
        json!({"install_id": INSTALL, "window_id": "win_big"}),
        Some("drop"),
    )
    .unwrap();
    assert_eq!(paged_rows(&mux), 0);
}

fn paged_rows(mux: &Arc<Mux>) -> i64 {
    mux.read_registry_state(|connection| {
        Ok(connection
            .query_row("SELECT COUNT(*) FROM window_record_parts", [], |row| row.get(0))?)
    })
    .unwrap()
}

#[test]
fn the_order_of_the_list_is_the_order_of_its_inserts_moves_and_removes() {
    let session = Session::new("window-record-patch-order");
    let mux = session.open();
    patch(&mux, WINDOW, "head", json!({"set": {"id": WINDOW}}));
    let mut model = Vec::<String>::new();
    // A fixed sequence of pseudo-random steps (a linear congruential generator).
    let mut state = 0x2545_f491_4f6c_dd1d_u64;
    let mut next = |bound: usize| {
        state =
            state.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        usize::try_from(state >> 33).unwrap() % bound.max(1)
    };
    for step in 0..600 {
        let choice = next(10);
        let operation = if model.len() < 4 || choice < 6 {
            // Insert a new key, or move one: before an entry, or last.
            let moving = if choice == 5 && !model.is_empty() {
                model.remove(next(model.len()))
            } else {
                key(step)
            };
            // Most go to one place, so its gap is used up many times.
            let at = if choice < 4 { 1.min(model.len()) } else { next(model.len() + 1) };
            let before = model.get(at).cloned();
            model.insert(at, moving.clone());
            json!({"workspace_keys": {"insert": [{"key": moving, "before": before}]}})
        } else {
            let removed = model.remove(next(model.len()));
            json!({"workspace_keys": {"remove": [removed]}})
        };
        patch(&mux, WINDOW, &format!("step-{step}"), operation);
    }
    assert_eq!(paged(&mux, WINDOW, "workspace_keys"), model);
    assert_eq!(listed(&mux, WINDOW)["record"]["workspace_keys"], json!(model));
}

#[test]
fn a_registry_that_opens_moves_whole_records_to_parts_before_any_request() {
    let session = Session::new("window-record-patch-open");
    let mux = session.open();
    let whole = whole_record(300);
    put_whole(&mux, "whole", &whole).unwrap();
    assert_eq!(paged_rows(&mux), 0);
    // A daemon without parts stops: the record stays whole. The next
    // daemon opens the registry and moves the lists.
    drop(mux);
    let mux = session.open();
    mux.stop_journal_maintenance();
    assert_eq!(paged_rows(&mux), 300 + 30);
    // Until its first patch the head keeps the lists, for an older daemon.
    let head: String = mux
        .read_registry_state(|connection| {
            Ok(connection
                .query_row("SELECT record_json FROM window_records", [], |row| row.get(0))?)
        })
        .unwrap();
    let head: Value = serde_json::from_str(&head).unwrap();
    assert_eq!(head["workspace_keys"], whole["workspace_keys"]);
    assert_eq!(head["parts"], 1);
    let record = listed(&mux, WINDOW);
    assert_eq!(record["revision"], "1", "the move is no revision of the record");
    assert_eq!(record["record"]["workspace_keys"], whole["workspace_keys"]);
    assert_eq!(record["record"]["selected_tabs"], whole["selected_tabs"]);
    // The first patch finds parts: it writes what a patch writes.
    let before = wal_bytes(&mux);
    patch(&mux, WINDOW, "first", json!({"set": {"order": 1}}));
    let first = wal_bytes(&mux) - before;
    let before = wal_bytes(&mux);
    patch(&mux, WINDOW, "second", json!({"set": {"order": 2}}));
    let second = wal_bytes(&mux) - before;
    // The first patch writes the head once without the lists it kept.
    let head_copy = 4 * u64::try_from(serde_json::to_string(&whole).unwrap().len()).unwrap();
    assert!(
        first <= second + head_copy + WAL_SLACK_BYTES,
        "the first patch wrote {first}, the next {second}"
    );
}

#[test]
fn a_patch_adopts_a_placeholder_record_and_replaces_what_it_held() {
    let session = Session::new("window-record-patch-adopt");
    let mux = session.open();
    // What the one-time copy of the `windows` projection leaves: a whole
    // record of the placeholder install at revision 1, with the fields the
    // projection had.
    let mut placeholder = whole_record(6);
    placeholder["frame"] = json!({"x": 1, "y": 2, "width": 3, "height": 4});
    placeholder["focused_panes"] = json!({key(0): id("pane", 0)});
    mux.read_registry_state({
        let record_json = serde_json::to_string(&placeholder).unwrap();
        move |connection| {
            connection.execute(
                "INSERT INTO window_records(
                   install_id, window_id, owner, revision, record_json, updated_at_ms
                 ) VALUES('install_unadopted', ?1, 'install_unadopted', 1, ?2, 0)",
                (WINDOW, record_json),
            )?;
            Ok(())
        }
    })
    .unwrap();
    // The app reads it as its base (revision 1) and patches from there: it
    // drops the fields and the entries its window does not have.
    let stale = send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "expected_revision": "0",
               "patch": {"set": {"order": 1}}}),
        Some("stale"),
    );
    assert_eq!(error_code(stale), "revision.conflict");
    let answer = send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "expected_revision": "1", "patch": {
            "set": {"order": 1},
            "unset": ["frame", "focused_panes"],
            "workspace_keys": {"remove": [key(5)], "insert": [{"key": key(9), "before": key(0)}]},
            "selected_tabs": {"set": {id("pane", 0): id("tab", 50)}},
        }}),
        Some("adopt"),
    )
    .unwrap();
    assert_eq!(answer["value"]["revision"], "2");
    assert_eq!(answer["value"]["id"], format!("{INSTALL}/{WINDOW}"));
    let records = read(&mux, "window_record.list", json!({}));
    assert_eq!(records.as_array().unwrap().len(), 1, "the placeholder is gone");
    let record = &records[0]["record"];
    let mut keys = vec![key(9)];
    keys.extend((0..5).map(key));
    assert_eq!(record["workspace_keys"], json!(keys));
    assert_eq!(record["selected_tabs"], json!({id("pane", 0): id("tab", 50)}));
    assert_eq!(record["order"], 1);
    assert!(record.get("frame").is_none() && record.get("focused_panes").is_none());
    // The first journal record of these ids names each one the record holds.
    let (subjects, _) = last_subjects(&mux);
    assert!(subjects.contains(&id("tab", 50)) && subjects.contains(&id("pane", 0)));
}
