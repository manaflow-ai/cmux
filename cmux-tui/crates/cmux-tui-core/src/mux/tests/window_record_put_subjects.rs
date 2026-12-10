//! test-category: guard why=each-window_record.put-named-190-to-300-journal-subjects-about-340-WAL-pages-a-put-2026-12-06
//!
//! A `window_record.put` names what it changed, not each tab its record
//! keeps (REGISTRY WAL, small writers). What it changed is each id it put
//! into the record or took out of it: the pane that gets the focus and the
//! pane that loses it.
//!
//! The app puts a window's whole record on every change, and the record
//! holds the selected tab of each pane the window showed (`selected_tabs`).
//! Each public id of a journal record's changes was a subject, with its pane,
//! screen and workspace, so a put that selected one tab named every tab of
//! the record. On one Mac (2026-12-06, 1,449 workspaces, a window record of
//! 98 selected tabs, one workspace added every 1.5 s) the puts were 13 to 19
//! of 100 journal records and 82 to 89 of 100 of their subjects (188 to 233
//! subjects a put), and in the write-ahead log a put's commit wrote 387
//! pages, 338 of them pages of `journal_subject_index_by_subject_sequence`,
//! against 22 to 55 pages for any other commit.
//!
//! The first test runs a real `Mux` on an on-disk registry at two session
//! sizes and measures, at the registry: the subjects of the journal record
//! of a put that shows one more pane, the rows of the subject index, and the
//! bytes the puts appended to the write-ahead log. Counts and bytes, not
//! times. It then puts a record that changes no id, one that drops a pane,
//! and one that adopts a placeholder record. The second test states which
//! ids a write changed, on documents alone.

use std::collections::BTreeSet;

use serde_json::{Value, json};

use super::*;
use crate::mux::resource_content::without_crosscheck;
use crate::state::window_record_store::PLACEHOLDER_INSTALL_ID;
use crate::state::window_records::WindowRecordChange;
use crate::workspace_registry::session_journal::subjects::changed_public_ids;

/// The session sizes: workspaces with one terminal each, so one pane and
/// one tab each (the measured record held 98 selected tabs).
const SMALL: usize = 16;
const LARGE: usize = 96;
/// Puts that show one more pane each.
const SWITCHES: usize = 8;
/// The subjects of a put that shows one more pane: the session; the tab it
/// selects with that tab's pane, screen and workspace; and the pane that
/// loses the focus with its screen and workspace.
const SWITCH_SUBJECTS: usize = 8;
/// Copies of the record a put writes to the write-ahead log: the
/// `window_records` row and the journal row, each on whole pages.
const RECORD_COPIES: u64 = 4;
/// Write-ahead log bytes a put may cost more in the large session than in
/// the small one, besides [`RECORD_COPIES`] of the larger record: 16 pages.
const WAL_SLACK_BYTES: u64 = 16 * 4096;
const OPERATION: &str = "window_record.put";
const INSTALL: &str = "install_a";
const WINDOW: &str = "win_1";
/// A window that an older daemon's projection left as a placeholder record.
const ADOPTED_WINDOW: &str = "win_2";

/// One workspace's only tab with its ancestors, by public id.
#[derive(Clone)]
struct Shown {
    workspace_key: String,
    workspace: String,
    screen: String,
    pane: String,
    tab: String,
}

impl Shown {
    /// The tab with its pane, screen and workspace.
    fn tab_path(&self) -> [(String, String); 4] {
        [
            ("tab".to_string(), self.tab.clone()),
            ("pane".to_string(), self.pane.clone()),
            ("screen".to_string(), self.screen.clone()),
            ("workspace".to_string(), self.workspace.clone()),
        ]
    }

    /// The pane with its screen and workspace.
    fn pane_path(&self) -> [(String, String); 3] {
        [
            ("pane".to_string(), self.pane.clone()),
            ("screen".to_string(), self.screen.clone()),
            ("workspace".to_string(), self.workspace.clone()),
        ]
    }
}

/// What the puts of one session cost.
struct Measured {
    workspaces: usize,
    record_bytes: u64,
    /// The subjects of the first put, which states the whole record.
    first_put_subjects: usize,
    /// The most subjects one switch put named.
    switch_subjects: usize,
    /// Write-ahead log bytes appended for each switch put.
    wal_bytes_per_put: u64,
    failures: Vec<String>,
}

fn shown(mux: &Mux) -> Vec<Shown> {
    mux.read_registry_state(|connection| {
        let mut statement = connection.prepare(
            "SELECT workspace.workspace_key, workspace.public_id, screen.public_id,
                    pane.public_id, tab.public_id
             FROM resource_tabs AS tab
             JOIN resource_panes AS pane ON pane.public_id = tab.pane_id
             JOIN resource_screens AS screen ON screen.public_id = pane.screen_id
             JOIN resource_workspaces AS workspace ON workspace.public_id = screen.workspace_id
             WHERE tab.deleted_revision IS NULL
             ORDER BY workspace.workspace_key",
        )?;
        let rows = statement
            .query_map([], |row| {
                Ok(Shown {
                    workspace_key: row.get(0)?,
                    workspace: row.get(1)?,
                    screen: row.get(2)?,
                    pane: row.get(3)?,
                    tab: row.get(4)?,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    })
    .unwrap()
}

/// The record the app puts (`WindowRecordMirror`): the window lists every
/// workspace, shows `focused`, and keeps the selected tab of the first
/// `kept` panes.
fn record(all: &[Shown], kept: usize, focused: &Shown) -> Value {
    let selected = all
        .iter()
        .take(kept)
        .map(|shown| (shown.pane.clone(), Value::String(shown.tab.clone())))
        .collect::<Map<_, _>>();
    json!({
        "id": WINDOW,
        "open": true,
        "order": 0,
        "workspace_key": focused.workspace_key,
        "workspace_keys": all.iter().map(|shown| shown.workspace_key.clone()).collect::<Vec<_>>(),
        "selected_tabs": selected,
        "focused_pane": focused.pane,
        "screen_id": focused.screen,
    })
}

/// The subjects of the journal record of resource revision `revision`, and
/// the rows the subject index holds for it.
fn subjects_at(mux: &Mux, revision: u64) -> (BTreeSet<(String, String)>, usize) {
    let (sequence, indexed) = mux
        .read_registry_state(|connection| {
            let sequence: i64 = connection.query_row(
                "SELECT sequence FROM session_journal WHERE resource_revision = ?1",
                [i64::try_from(revision)?],
                |row| row.get(0),
            )?;
            let indexed: i64 = connection.query_row(
                "SELECT COUNT(*) FROM journal_subject_index WHERE sequence = ?1",
                [sequence],
                |row| row.get(0),
            )?;
            Ok((u64::try_from(sequence)?, usize::try_from(indexed)?))
        })
        .unwrap();
    let page = mux.session_journal_after(sequence - 1, 1).unwrap();
    let record = page.records.first().expect("the put's journal record");
    assert_eq!(record.sequence, sequence);
    assert_eq!(record.kind, OPERATION);
    let subjects =
        record.subjects.iter().map(|subject| (subject.kind.clone(), subject.id.clone())).collect();
    (subjects, indexed)
}

fn measure(workspaces: usize) -> Measured {
    let root = std::env::temp_dir().join(format!(
        "cmux-window-record-subjects-{workspaces}-{}",
        crate::workspace_registry::new_uuid_v4()
    ));
    let mux = without_crosscheck(|| {
        workspace_close_cost::session_in(
            open_persistent_test_mux("window-record-subjects", &root),
            workspaces,
        )
    });
    // The worker would checkpoint and seal on its own ticks, which commit.
    mux.stop_journal_maintenance();
    let all = shown(&mux);
    assert_eq!(all.len(), workspaces, "one live tab for each workspace");
    let session = mux
        .read_registry_state(|connection| {
            Ok(connection.query_row(
                "SELECT value FROM meta WHERE key = 'session_public_id'",
                [],
                |row| row.get::<_, String>(0),
            )?)
        })
        .unwrap();
    let put_window = |key: &str, window: &str, record: &Value| {
        mux.state_window_record(
            &WorkspaceMutation::by_local_user(key, "window-record-subjects-test").unwrap(),
            OPERATION,
            INSTALL,
            window,
            None,
            WindowRecordChange::Put { record: record.clone() },
        )
        .unwrap_or_else(|error| panic!("put {key} failed: {error:?}"))
    };
    let put = |key: String, record: &Value| put_window(&key, WINDOW, record);
    let session_subject = ("session".to_string(), session.clone());
    let mut failures = Vec::new();

    // The first put states the record: each tab it keeps is new to it.
    let kept = workspaces - SWITCHES;
    let first = put("put-first".into(), &record(&all, kept, &all[0]));
    let (first_subjects, _) = subjects_at(&mux, first.revision);
    let first_tabs = first_subjects.iter().filter(|(kind, _)| kind == "tab").count();
    if first_tabs != kept {
        failures.push(format!(
            "the first put of a record of {kept} selected tabs must name each of them: it names \
             {first_tabs} tabs"
        ));
    }

    // Each switch shows one more pane: the record keeps its selected tab and
    // names it as the focused pane and the shown screen, in place of the
    // pane and the screen that it showed.
    let wal_before = mux.write_path_stats().registry_wal_frame_bytes;
    let mut switch_subjects = 0;
    for switch in 0..SWITCHES {
        let focused = &all[kept + switch];
        let left = if switch == 0 { &all[0] } else { &all[kept + switch - 1] };
        let commit = put(format!("put-switch-{switch}"), &record(&all, kept + switch + 1, focused));
        let (subjects, indexed) = subjects_at(&mux, commit.revision);
        switch_subjects = switch_subjects.max(subjects.len());
        let expected = std::iter::once(session_subject.clone())
            .chain(focused.tab_path())
            .chain(left.pane_path())
            .collect::<BTreeSet<_>>();
        if subjects != expected {
            let kept_tabs =
                subjects.iter().filter(|(kind, id)| kind == "tab" && *id != focused.tab).count();
            failures.push(format!(
                "switch {switch} of {workspaces} workspaces: a put that shows one more pane must \
                 name the session, that pane's tab with its ancestors and the pane that loses \
                 the focus with its ancestors ({SWITCH_SUBJECTS} subjects): it names {} \
                 subjects, {kept_tabs} of them tabs the record only keeps, and misses {}",
                subjects.len(),
                expected.difference(&subjects).count(),
            ));
        }
        if indexed != subjects.len() {
            failures.push(format!(
                "switch {switch}: the subject index holds {indexed} rows for a record of {} \
                 subjects",
                subjects.len()
            ));
        }
    }
    let wal_bytes_per_put = (mux.write_path_stats().registry_wal_frame_bytes - wal_before)
        / u64::try_from(SWITCHES).unwrap();
    let record_bytes = u64::try_from(
        serde_json::to_string(&record(&all, workspaces, &all[workspaces - 1])).unwrap().len(),
    )
    .unwrap();

    // A put that changes no id of the record names the session alone.
    let mut last = record(&all, workspaces, &all[workspaces - 1]);
    last["order"] = json!(1);
    let (subjects, _) = subjects_at(&mux, put("put-order".into(), &last).revision);
    if subjects != BTreeSet::from([session_subject.clone()]) {
        failures.push(format!(
            "a put that changes no id of its record must name the session alone: it names {} \
             subjects",
            subjects.len()
        ));
    }

    // A put that drops a pane from the record names the tab it took out.
    last["selected_tabs"].as_object_mut().unwrap().remove(&all[0].pane);
    let (subjects, _) = subjects_at(&mux, put("put-drop".into(), &last).revision);
    let expected =
        std::iter::once(session_subject.clone()).chain(all[0].tab_path()).collect::<BTreeSet<_>>();
    if subjects != expected {
        failures.push(format!(
            "a put that drops one pane must name the session and that pane's tab with its \
             ancestors: it names {} subjects and misses {}",
            subjects.len(),
            expected.difference(&subjects).count(),
        ));
    }

    // The readers are unchanged: the stored record is the last one put.
    let stored =
        mux.read_registry_state(crate::state::window_record_store::record_snapshots).unwrap();
    if stored.len() != 1 || stored[0]["record"] != last {
        failures
            .push(format!("the stored record is not the last one put: {} stored", stored.len()));
    }

    // A put that adopts a placeholder record (a window an older daemon's
    // projection left) is the first journal record of its ids: it names
    // each of them, also those the placeholder held.
    let mut adopted = record(&all, workspaces, &all[0]);
    adopted["id"] = json!(ADOPTED_WINDOW);
    mux.read_registry_state(|connection| {
        connection.execute(
            "INSERT INTO window_records(
               install_id, window_id, owner, revision, record_json, updated_at_ms
             ) VALUES(?1, ?2, ?1, 1, ?3, 0)",
            (PLACEHOLDER_INSTALL_ID, ADOPTED_WINDOW, serde_json::to_string(&adopted)?),
        )?;
        Ok(())
    })
    .unwrap();
    let commit = put_window("put-adopt", ADOPTED_WINDOW, &adopted);
    let (subjects, _) = subjects_at(&mux, commit.revision);
    let adopted_tabs = subjects.iter().filter(|(kind, _)| kind == "tab").count();
    if adopted_tabs != workspaces {
        failures.push(format!(
            "a put that adopts a placeholder record of {workspaces} selected tabs must name each \
             of them: it names {adopted_tabs} tabs"
        ));
    }

    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);
    Measured {
        workspaces,
        record_bytes,
        first_put_subjects: first_subjects.len(),
        switch_subjects,
        wal_bytes_per_put,
        failures,
    }
}

#[test]
fn a_window_record_put_names_what_it_changed_at_any_session_size() {
    let small = measure(SMALL);
    let large = measure(LARGE);
    for measured in [&small, &large] {
        println!(
            "window_record_put_subjects: workspaces={} record_bytes={} first_put_subjects={} \
             switch_put_subjects={} wal_bytes_per_switch_put={}",
            measured.workspaces,
            measured.record_bytes,
            measured.first_put_subjects,
            measured.switch_subjects,
            measured.wal_bytes_per_put,
        );
    }
    let mut failures = small.failures.clone();
    failures.extend(large.failures.clone());
    if small.switch_subjects != large.switch_subjects {
        failures.push(format!(
            "the subjects of a put that shows one more pane grow with the session: {} at {SMALL} \
             workspaces, {} at {LARGE}",
            small.switch_subjects, large.switch_subjects
        ));
    }
    // The write-ahead log bytes of a put grow with its record (the app puts
    // it whole), not with the index rows of each tab the record keeps.
    let allowed = small.wal_bytes_per_put
        + RECORD_COPIES * large.record_bytes.saturating_sub(small.record_bytes)
        + WAL_SLACK_BYTES;
    if large.wal_bytes_per_put > allowed {
        failures.push(format!(
            "a put that shows one more pane appends {} bytes to the write-ahead log at {LARGE} \
             workspaces against {} at {SMALL} (records of {} and {} bytes; allowed {allowed}): \
             the put writes pages for what it did not change",
            large.wal_bytes_per_put,
            small.wal_bytes_per_put,
            large.record_bytes,
            small.record_bytes,
        ));
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// A public id of `kind`'s prefix.
fn public_id(prefix: &str, number: u8) -> String {
    format!("{prefix}_{number:032x}")
}

fn ids(ids: &[&String]) -> BTreeSet<String> {
    ids.iter().map(|id| (*id).clone()).collect()
}

#[test]
fn the_ids_a_write_changed_are_those_it_put_into_the_document_or_took_out() {
    let (pane_1, pane_2) = (public_id("pane", 1), public_id("pane", 2));
    let (tab_1, tab_2, tab_3) = (public_id("tab", 1), public_id("tab", 2), public_id("tab", 3));
    let (screen_1, screen_2) = (public_id("screen", 1), public_id("screen", 2));
    let document = |selected: &[(&String, &String)], focused: &String, screen: &String| {
        let selected = selected
            .iter()
            .map(|(pane, tab)| ((*pane).clone(), Value::String((*tab).clone())))
            .collect::<Map<_, _>>();
        json!({
            "id": "win_1",
            "open": true,
            "order": 0,
            "workspace_key": "key-1",
            "workspace_keys": ["key-1", "key-2"],
            "selected_tabs": selected,
            "focused_pane": focused,
            "screen_id": screen,
        })
    };
    let stored = document(&[(&pane_1, &tab_1), (&pane_2, &tab_2)], &pane_1, &screen_1);

    // No stored document: each id of the document. The keys of
    // `selected_tabs` are no values; their tabs name them as ancestors.
    assert_eq!(changed_public_ids(None, &stored), ids(&[&tab_1, &tab_2, &pane_1, &screen_1]));
    // The same document, and one where only other fields change: nothing.
    assert_eq!(changed_public_ids(Some(&stored), &stored), BTreeSet::new());
    let mut other_fields = stored.clone();
    other_fields["open"] = json!(false);
    other_fields["order"] = json!(3);
    other_fields["workspace_key"] = json!("key-2");
    other_fields["workspace_keys"] = json!(["key-2", "key-1", "key-3"]);
    assert_eq!(changed_public_ids(Some(&stored), &other_fields), BTreeSet::new());
    // The focus moves: the source and the destination.
    let moved = document(&[(&pane_1, &tab_1), (&pane_2, &tab_2)], &pane_2, &screen_2);
    assert_eq!(
        changed_public_ids(Some(&stored), &moved),
        ids(&[&pane_1, &pane_2, &screen_1, &screen_2])
    );
    // A pane selects another tab: the tab it showed and the one it shows.
    let selected = document(&[(&pane_1, &tab_1), (&pane_2, &tab_3)], &pane_1, &screen_1);
    assert_eq!(changed_public_ids(Some(&stored), &selected), ids(&[&tab_2, &tab_3]));
    // A pane leaves the document, and one enters it.
    let dropped = document(&[(&pane_2, &tab_2)], &pane_1, &screen_1);
    assert_eq!(changed_public_ids(Some(&stored), &dropped), ids(&[&tab_1]));
    assert_eq!(changed_public_ids(Some(&dropped), &stored), ids(&[&tab_1]));
    // A field that leaves the document gives the id it held.
    let mut unfocused = stored.clone();
    unfocused.as_object_mut().unwrap().remove("focused_pane");
    assert_eq!(changed_public_ids(Some(&stored), &unfocused), ids(&[&pane_1]));

    // A position in an array is no place: items that only move give
    // nothing; an item that enters or leaves is named.
    let list = |tabs: &[&String]| json!({"tabs": tabs});
    assert_eq!(
        changed_public_ids(Some(&list(&[&tab_1, &tab_2])), &list(&[&tab_2, &tab_1])),
        BTreeSet::new()
    );
    assert_eq!(
        changed_public_ids(Some(&list(&[&tab_1, &tab_2])), &list(&[&tab_2, &tab_3])),
        ids(&[&tab_1, &tab_3])
    );
    // A value of another kind in the place of an object: each id of both.
    assert_eq!(
        changed_public_ids(
            Some(&json!({"at": {"pane": pane_1, "tab": tab_1}})),
            &json!({"at": tab_2})
        ),
        ids(&[&pane_1, &tab_1, &tab_2])
    );
}
