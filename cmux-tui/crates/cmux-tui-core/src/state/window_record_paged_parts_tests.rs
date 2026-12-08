//! test-category: guard why=the-apps-saved-windows-were-written-whole-on-each-change-800KB-at-15000-workspaces-2026-12-07
//!
//! A window record keeps what its app needs to open the window again, the
//! pane last focused in each workspace and the machine of each workspace on
//! another machine, as parts no whole record carries
//! (`window_record_parts::PAGED_PARTS`, capability `window-record-patch-v2`).
//!
//! The app wrote them in its saved windows (the `windows` frontend
//! projection), whole on each change: 53 bytes a workspace measured on one
//! Mac, about 800 KB at 15,000 workspaces, refused past 1 MiB. The tests run
//! a real `Mux` on an on-disk registry and measure, for a window of 96,
//! 1,500 and 15,000 workspaces: that each write is accepted, the subjects of
//! a change's journal record and the bytes it appends to the write-ahead
//! log. Counts and bytes; the times are printed, not judged.

use std::time::Instant;

use serde_json::{Value, json};

use super::tests::Session;
use super::window_record_patch_tests::{
    CHANGES, INSTALL, WAL_SLACK_BYTES, WINDOW, id, key, last_subjects, listed, paged, patch,
    put_whole, wal_bytes, whole_record,
};
use super::window_record_store::MAX_RECORD_BYTES;

/// Workspaces of one write that fills the lists: with a focused pane for
/// each and a machine for one in ten, under the 1,024 operations of a patch.
const FILL: usize = 400;

struct Measured {
    workspaces: usize,
    fill_wal_bytes: u64,
    fill_ms: u128,
    /// Subjects and log bytes of a change that shows another workspace and
    /// remembers the pane focused in it.
    focus_subjects: usize,
    focus_wal_bytes: u64,
    /// Log bytes of a change that moves one workspace to another machine.
    machine_wal_bytes: u64,
}

fn measure(workspaces: usize) -> Measured {
    let session = Session::new("window-record-paged-parts-cost");
    let mux = session.open();
    mux.stop_journal_maintenance();
    patch(&mux, WINDOW, "head", json!({"set": {"id": WINDOW, "open": true, "order": 0}}));
    let (mut fill_wal_bytes, mut fill_ms) = (0_u64, 0_u128);
    for (chunk, start) in (0..workspaces).step_by(FILL).enumerate() {
        let end = (start + FILL).min(workspaces);
        let inserts = (start..end)
            .map(|index| json!({"key": key(index), "before": null}))
            .collect::<Vec<_>>();
        let focused = (start..end)
            .map(|index| (key(index), json!(id("pane", index))))
            .collect::<serde_json::Map<_, _>>();
        let machines = (start..end)
            .filter(|index| index % 10 == 0)
            .map(|index| (key(index), json!(format!("machine-{}", index % 7))))
            .collect::<serde_json::Map<_, _>>();
        let (before, started) = (wal_bytes(&mux), Instant::now());
        patch(
            &mux,
            WINDOW,
            &format!("fill-{chunk}"),
            json!({
                "workspace_keys": {"insert": inserts},
                "focused_panes": {"set": focused},
                "workspace_machines": {"set": machines},
            }),
        );
        fill_ms = fill_ms.max(started.elapsed().as_millis());
        fill_wal_bytes = fill_wal_bytes.max(wal_bytes(&mux) - before);
    }
    assert_eq!(paged(&mux, WINDOW, "workspace_keys").len(), workspaces);
    assert_eq!(paged(&mux, WINDOW, "focused_panes").len(), workspaces);
    assert_eq!(paged(&mux, WINDOW, "workspace_machines").len(), workspaces.div_ceil(10));
    // The whole record, and one too large to be whole, never carries them.
    let record = listed(&mux, WINDOW)["record"].clone();
    assert!(record.get("focused_panes").is_none(), "{workspaces}: {record}");
    assert!(record.get("workspace_machines").is_none(), "{workspaces}: {record}");
    if let Some(omitted) = record.get("parts_omitted") {
        assert_eq!(omitted, &json!({"workspace_keys": workspaces}), "{workspaces}");
    } else {
        assert_eq!(record["workspace_keys"].as_array().map(Vec::len), Some(workspaces));
        assert!(serde_json::to_string(&record).unwrap().len() <= MAX_RECORD_BYTES);
    }

    // A change shows another workspace and remembers the pane focused in it.
    let before = wal_bytes(&mux);
    let mut focus_subjects = 0;
    for change in 0..CHANGES {
        let pane = id("pane", 1_000_000 + change);
        patch(
            &mux,
            WINDOW,
            &format!("focus-{change}"),
            json!({
                "set": {"focused_pane": pane, "workspace_key": key(change)},
                "focused_panes": {"set": {key(change): pane}},
            }),
        );
        let (subjects, indexed) = last_subjects(&mux);
        assert_eq!(indexed, subjects.len(), "one index row for each subject");
        focus_subjects = focus_subjects.max(subjects.len());
    }
    let changes = u64::try_from(CHANGES).unwrap();
    let focus_wal_bytes = (wal_bytes(&mux) - before) / changes;
    assert_eq!(paged(&mux, WINDOW, "focused_panes").len(), workspaces);

    // A change moves one workspace to another machine, and one back to this Mac.
    let before = wal_bytes(&mux);
    for change in 0..CHANGES {
        let member = if change % 2 == 0 {
            json!({"set": {key(change + 1): "machine-new"}})
        } else {
            json!({"remove": [key(change)]})
        };
        patch(&mux, WINDOW, &format!("machine-{change}"), json!({"workspace_machines": member}));
    }
    let machine_wal_bytes = (wal_bytes(&mux) - before) / changes;
    mux.shutdown();
    Measured {
        workspaces,
        fill_wal_bytes,
        fill_ms,
        focus_subjects,
        focus_wal_bytes,
        machine_wal_bytes,
    }
}

#[test]
fn a_focus_or_machine_change_costs_the_same_at_96_1500_and_15000_workspaces() {
    let measured = [96, 1_500, 15_000].map(measure);
    for size in &measured {
        eprintln!(
            "window_record_paged_parts_cost: workspaces={} fill_wal_bytes={} fill_ms={} \
             focus_subjects={} focus_wal_bytes={} machine_wal_bytes={}",
            size.workspaces,
            size.fill_wal_bytes,
            size.fill_ms,
            size.focus_subjects,
            size.focus_wal_bytes,
            size.machine_wal_bytes,
        );
    }
    let [small, middle, large] = &measured;
    for other in [middle, large] {
        assert_eq!(
            other.focus_subjects, small.focus_subjects,
            "a focus change names as many subjects at {} workspaces as at {}",
            other.workspaces, small.workspaces
        );
        for (what, bytes, base) in [
            ("focus", other.focus_wal_bytes, small.focus_wal_bytes),
            ("machine", other.machine_wal_bytes, small.machine_wal_bytes),
        ] {
            assert!(
                bytes <= base + WAL_SLACK_BYTES,
                "a {what} change of a window of {} workspaces appended {bytes} bytes to the log, \
                 one of {} appended {base}",
                other.workspaces,
                small.workspaces
            );
        }
    }
}

#[test]
fn a_whole_record_never_carries_the_paged_parts_and_a_whole_put_drops_them() {
    let session = Session::new("window-record-paged-parts-whole");
    let mux = session.open();
    patch(
        &mux,
        WINDOW,
        "patch",
        json!({
            "set": {"id": WINDOW, "open": true, "workspace_key": key(0)},
            "workspace_keys": {"insert": [{"key": key(0), "before": null}, {"key": key(1), "before": null}]},
            "selected_tabs": {"set": {id("pane", 0): id("tab", 0)}},
            "focused_panes": {"set": {key(0): id("pane", 0), key(1): id("pane", 1)}},
            "workspace_machines": {"set": {key(1): "machine-a"}},
        }),
    );
    // A patch cannot state them as fields of the head.
    for field in ["focused_panes", "workspace_machines"] {
        let refused = super::tests::send(
            &mux,
            "window_record.put",
            json!({"install_id": INSTALL, "window_id": WINDOW, "patch": {"set": {field: {}}}}),
            Some(&format!("as-field-{field}")),
        );
        assert!(refused.is_err(), "{field} set as a field: {refused:?}");
    }
    let whole = json!({
        "id": WINDOW, "open": true, "workspace_key": key(0),
        "workspace_keys": [key(0), key(1)],
        "selected_tabs": {id("pane", 0): id("tab", 0)},
    });
    assert_eq!(listed(&mux, WINDOW)["record"], whole);
    let stored = |mux: &std::sync::Arc<crate::mux::Mux>| -> Value {
        mux.read_registry_state(|connection| {
            let json: String = connection.query_row(
                "SELECT record_json FROM window_records WHERE window_id = ?1",
                [WINDOW],
                |row| row.get(0),
            )?;
            Ok(serde_json::from_str(&json)?)
        })
        .unwrap()
    };
    mux.shutdown();
    drop(mux);

    // The copy a daemon that stops leaves for an older one is the whole
    // record: without them. The rows stay, and this daemon pages them.
    let mux = session.open();
    let mut copy = stored(&mux);
    copy.as_object_mut().unwrap().remove(super::window_record_parts::PARTS_FIELD);
    assert_eq!(copy, whole);
    let mut focused = paged(&mux, WINDOW, "focused_panes");
    focused.sort();
    assert_eq!(focused, vec![key(0), key(1)]);
    assert_eq!(paged(&mux, WINDOW, "workspace_machines"), vec![key(1)]);
    let page = super::tests::read(
        &mux,
        "window_record.list",
        json!({"install_id": INSTALL, "window_id": WINDOW, "part": "focused_panes"}),
    );
    assert_eq!(page[0]["record"]["focused_panes"][key(1)], id("pane", 1));

    // An app without patches puts the record whole: every row goes.
    put_whole(&mux, "whole-again", &whole_record(3)).unwrap();
    assert!(paged(&mux, WINDOW, "focused_panes").is_empty());
    assert!(paged(&mux, WINDOW, "workspace_machines").is_empty());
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
}

#[test]
fn the_whole_reads_name_the_parts_a_whole_record_carries() {
    // `window_record_parts::lists` and `whole_part_counts` name these in
    // their statements (`WHOLE_PARTS_SQL`), so a whole read never reads the
    // rows of a paged part.
    let whole = super::window_record_parts::PARTS
        .iter()
        .map(|(part, _)| *part)
        .filter(|part| super::window_record_parts::in_whole_record(part))
        .map(|part| format!("'{part}'"))
        .collect::<Vec<_>>();
    assert_eq!(format!("({})", whole.join(", ")), super::window_record_parts::WHOLE_PARTS_SQL);
}

#[test]
fn a_record_too_large_to_be_whole_omits_the_parts_a_whole_record_carries_and_no_other() {
    let session = Session::new("window-record-paged-parts-omitted");
    let mux = session.open();
    mux.stop_journal_maintenance();
    // Long keys pass the limit of a whole record with few entries.
    let long = |index: usize| format!("{}-{}", key(index), "k".repeat(1_000));
    let (entries, chunk) = (MAX_RECORD_BYTES / 1_000 + 50, 50);
    patch(&mux, WINDOW, "head", json!({"set": {"id": WINDOW, "open": true, "order": 0}}));
    for (number, start) in (0..entries).step_by(chunk).enumerate() {
        let end = (start + chunk).min(entries);
        let inserts = (start..end)
            .map(|index| json!({"key": long(index), "before": null}))
            .collect::<Vec<_>>();
        patch(
            &mux,
            WINDOW,
            &format!("fill-{number}"),
            json!({"workspace_keys": {"insert": inserts}}),
        );
    }
    patch(
        &mux,
        WINDOW,
        "maps",
        json!({
            "selected_tabs": {"set": {id("pane", 0): id("tab", 0)}},
            "focused_panes": {"set": {long(0): id("pane", 0), long(1): id("pane", 1)}},
            "workspace_machines": {"set": {long(1): "machine-a"}},
        }),
    );
    let record = listed(&mux, WINDOW)["record"].clone();
    assert_eq!(
        record["parts_omitted"],
        json!({"workspace_keys": entries, "selected_tabs": 1}),
        "the head names the parts a whole record carries, with their entries"
    );
    for part in ["workspace_keys", "selected_tabs", "focused_panes", "workspace_machines"] {
        assert!(record.get(part).is_none(), "{part} in a head that omits its parts");
    }
    assert_eq!(paged(&mux, WINDOW, "focused_panes").len(), 2);
    assert_eq!(paged(&mux, WINDOW, "workspace_machines"), vec![long(1)]);
}

#[test]
fn a_patch_that_adopts_a_placeholder_keeps_the_paged_entries_it_does_not_name() {
    let session = Session::new("window-record-paged-parts-adopt");
    let mux = session.open();
    // The one-time copy of the app's saved windows: a whole record of the
    // placeholder install, which states both lists as fields.
    let mut placeholder = whole_record(4);
    placeholder["focused_panes"] =
        json!({key(0): id("pane", 0), key(1): id("pane", 1), key(2): id("pane", 2)});
    placeholder["workspace_machines"] = json!({key(1): "machine-a", key(3): "machine-b"});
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
    // The app reads each list of the placeholder as its base: the pages come
    // from the record's own fields.
    let page = |mux: &std::sync::Arc<crate::mux::Mux>, install: &str, part: &str| -> Value {
        super::tests::read(
            mux,
            "window_record.list",
            json!({"install_id": install, "window_id": WINDOW, "part": part}),
        )[0]["record"][part]
            .clone()
    };
    assert_eq!(page(&mux, "install_unadopted", "focused_panes"), placeholder["focused_panes"]);
    assert_eq!(
        page(&mux, "install_unadopted", "workspace_machines"),
        placeholder["workspace_machines"]
    );
    // Its patch names what differs in its window: one pane, one machine
    // gone. Each entry it does not name stays, as a row now.
    super::tests::send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": WINDOW, "expected_revision": "1", "patch": {
            "set": {"every_list": true},
            "focused_panes": {"set": {key(1): id("pane", 9)}},
            "workspace_machines": {"remove": [key(3)]},
        }}),
        Some("adopt"),
    )
    .unwrap();
    assert_eq!(
        page(&mux, INSTALL, "focused_panes"),
        json!({key(0): id("pane", 0), key(1): id("pane", 9), key(2): id("pane", 2)})
    );
    assert_eq!(page(&mux, INSTALL, "workspace_machines"), json!({key(1): "machine-a"}));
    // The record read whole is the placeholder's, without the two lists.
    let record = listed(&mux, WINDOW)["record"].clone();
    let mut whole = whole_record(4);
    whole["every_list"] = json!(true);
    assert_eq!(record, whole);

    // An app from before the two lists adopts a placeholder by dropping the
    // fields its window does not have: the names of the two lists among
    // them. That changes no row; this daemon's app reads the rows and
    // patches them to what its window holds before it relies on them.
    let other = "win_2";
    let mut placeholder = whole_record(2);
    placeholder["id"] = json!(other);
    placeholder["focused_panes"] = json!({key(0): id("pane", 0)});
    mux.read_registry_state({
        let record_json = serde_json::to_string(&placeholder).unwrap();
        move |connection| {
            connection.execute(
                "INSERT INTO window_records(
                   install_id, window_id, owner, revision, record_json, updated_at_ms
                 ) VALUES('install_unadopted', ?1, 'install_unadopted', 1, ?2, 0)",
                (other, record_json),
            )?;
            Ok(())
        }
    })
    .unwrap();
    super::tests::send(
        &mux,
        "window_record.put",
        json!({"install_id": INSTALL, "window_id": other, "expected_revision": "1",
               "patch": {"unset": ["focused_panes", "workspace_machines"]}}),
        Some("adopt-older"),
    )
    .unwrap();
    let record = listed(&mux, other)["record"].clone();
    assert!(record.get("focused_panes").is_none() && record.get("every_list").is_none());
    assert_eq!(paged(&mux, other, "focused_panes"), vec![key(0)]);
}

/// A record a daemon and an app from before these two parts wrote: its lists
/// are rows of `workspace_keys` and `selected_tabs` alone and its head has
/// no `every_list`, in the shape read from a session of 1,500 workspaces on
/// one Mac (2026-12-08): 1,498 keys and 157 selected tabs. This daemon
/// reads it whole as it was and answers empty pages of the two parts it
/// never held. The first patch of an app that keeps every list here adds
/// their entries and marks the head, and changes no other entry.
#[test]
fn a_record_written_before_the_paged_parts_keeps_its_lists_when_they_are_added() {
    const KEYS: usize = 1_498;
    const TABS: usize = 157;
    let session = Session::new("window-record-paged-parts-older-record");
    let mux = session.open();
    let tabs = (0..TABS)
        .map(|index| (id("pane", index), json!(id("tab", index))))
        .collect::<serde_json::Map<_, _>>();
    let indexes = (0..KEYS).collect::<Vec<_>>();
    for (round, chunk) in indexes.chunks(500).enumerate() {
        let inserts = chunk
            .iter()
            .map(|index| json!({"key": key(*index), "before": null}))
            .collect::<Vec<_>>();
        let mut older = json!({"workspace_keys": {"insert": inserts}});
        if round == 0 {
            older["set"] = json!({"id": WINDOW, "open": true, "workspace_key": key(7)});
            older["selected_tabs"] = json!({"set": tabs.clone()});
        }
        patch(&mux, WINDOW, &format!("older-{round}"), older);
    }
    let keys = (0..KEYS).map(key).collect::<Vec<_>>();
    let whole = json!({
        "id": WINDOW, "open": true, "workspace_key": key(7),
        "workspace_keys": keys.clone(),
        "selected_tabs": tabs,
    });
    assert_eq!(listed(&mux, WINDOW)["record"], whole);
    assert!(paged(&mux, WINDOW, "focused_panes").is_empty());
    assert!(paged(&mux, WINDOW, "workspace_machines").is_empty());
    mux.shutdown();
    drop(mux);

    // The next start, and the first patch of an app that keeps every list.
    let mux = session.open();
    let panes = (0..TABS)
        .map(|index| (key(index), json!(id("pane", index))))
        .collect::<serde_json::Map<_, _>>();
    let machines = (0..TABS)
        .filter(|index| index % 10 == 0)
        .map(|index| (key(index), json!("machine-a")))
        .collect::<serde_json::Map<_, _>>();
    patch(
        &mux,
        WINDOW,
        "every-list",
        json!({
            "set": {"every_list": true, "workspace_key": key(900)},
            "selected_tabs": {"set": {id("pane", 3): id("tab", 9_000)}},
            "focused_panes": {"set": panes},
            "workspace_machines": {"set": machines},
        }),
    );
    let mut expected = whole;
    expected["every_list"] = json!(true);
    expected["workspace_key"] = json!(key(900));
    expected["selected_tabs"][id("pane", 3)] = json!(id("tab", 9_000));
    assert_eq!(listed(&mux, WINDOW)["record"], expected);
    assert_eq!(paged(&mux, WINDOW, "workspace_keys"), keys);
    assert_eq!(paged(&mux, WINDOW, "selected_tabs").len(), TABS);
    let mut focused = paged(&mux, WINDOW, "focused_panes");
    focused.sort();
    assert_eq!(focused, (0..TABS).map(key).collect::<Vec<_>>());
    assert_eq!(paged(&mux, WINDOW, "workspace_machines").len(), 16);
}
