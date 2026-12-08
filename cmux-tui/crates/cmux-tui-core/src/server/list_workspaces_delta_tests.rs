//! `workspace-list-delta-v1`: the ring of changed ids, and a daemon that answers one rename with
//! one entry.

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::{Command, handle_command};
use cmux_json::JsonSet as _;

fn cursor(ring: &WorkspaceDeltaRing, seq: u64) -> DeltaCursor {
    DeltaCursor::at(ring.epoch(), seq)
}

fn ids(delta: &Delta) -> Vec<u64> {
    delta.ids.iter().copied().collect()
}

#[test]
fn the_first_read_is_the_baseline_and_a_change_moves_only_its_id() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 8);
    assert_eq!(ring.since(&cursor(&ring, 0)), None, "no tree read yet");
    let base = ring.record(&[(1, 10), (2, 20), (3, 30)], 0);
    assert_eq!(base, 1);
    assert_eq!(ring.since(&cursor(&ring, base)), Some(Delta::default()));
    // The same tree again moves nothing.
    assert_eq!(ring.record(&[(1, 10), (2, 20), (3, 30)], 0), base);
    let renamed = ring.record(&[(1, 10), (2, 21), (3, 30)], 0);
    assert_eq!(renamed, 2);
    let delta = ring.since(&cursor(&ring, base)).unwrap();
    assert_eq!(ids(&delta), vec![2]);
    assert!(!delta.order && !delta.groups);
    assert_eq!(ring.since(&cursor(&ring, renamed)), Some(Delta::default()));
}

#[test]
fn a_removed_or_added_id_and_a_new_order_or_groups_say_so() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 8);
    let base = ring.record(&[(1, 10), (2, 20)], 0);
    ring.record(&[(2, 20), (3, 30)], 0);
    let delta = ring.since(&cursor(&ring, base)).unwrap();
    assert_eq!(ids(&delta), vec![1, 3], "1 went away, 3 came");
    assert!(delta.order);
    let moved = ring.seq();
    ring.record(&[(3, 30), (2, 20)], 0);
    let delta = ring.since(&cursor(&ring, moved)).unwrap();
    assert!(delta.ids.is_empty() && delta.order && !delta.groups);
    let reordered = ring.seq();
    ring.record(&[(3, 30), (2, 20)], 7);
    let delta = ring.since(&cursor(&ring, reordered)).unwrap();
    assert!(delta.ids.is_empty() && !delta.order && delta.groups);
}

#[test]
fn the_ring_holds_each_id_once_and_a_cursor_older_than_it_gets_none() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 4);
    let base = ring.record(&[(1, 0), (2, 0)], 0);
    // A thousand retitles of one workspace hold one id: every cursor stays answerable.
    for round in 1..=1000u64 {
        ring.record(&[(1, round), (2, 0)], 0);
    }
    assert_eq!(ring.seq(), base + 1000);
    assert_eq!(ids(&ring.since(&cursor(&ring, base)).unwrap()), vec![1]);
    // Four more distinct ids change one after another: 1 (the oldest) leaves the ring.
    let mut entries = vec![(1, 1000), (2, 0)];
    for id in 3..=6u64 {
        entries.push((id, 0));
        ring.record(&entries, 0);
    }
    let after_one = base + 1000;
    assert_eq!(ring.since(&cursor(&ring, base)), None, "older than the ring");
    assert_eq!(ring.since(&cursor(&ring, after_one - 1)), None, "1 left at its seq");
    let delta = ring.since(&cursor(&ring, after_one)).unwrap();
    assert_eq!(ids(&delta), vec![3, 4, 5, 6]);
    // A change bigger than the whole ring leaves no seq before it answerable.
    let before = ring.seq();
    let many = (1..=9u64).map(|id| (id, 99)).collect::<Vec<_>>();
    ring.record(&many, 0);
    assert_eq!(ring.since(&cursor(&ring, before)), None);
    assert_eq!(ring.since(&cursor(&ring, ring.seq())), Some(Delta::default()));
}

#[test]
fn another_epoch_or_a_seq_never_given_gets_none() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 8);
    let base = ring.record(&[(1, 0)], 0);
    assert_eq!(ring.since(&DeltaCursor::at("other", base)), None);
    assert_eq!(ring.since(&cursor(&ring, base + 1)), None, "a seq from the future");
}

fn run(mux: &Arc<Mux>, request: Value) -> Value {
    let command: Command = serde_json::from_value(request).unwrap();
    let (writer, _) = captured_writer();
    handle_command(mux, mux.local_test_client(0), command, &writer).unwrap()
}

fn list_since(mux: &Arc<Mux>, epoch: &Value, seq: &Value) -> Value {
    run(mux, json!({"cmd": "list-workspaces", "since": {"epoch": epoch, "seq": seq}}))
}

#[test]
fn one_rename_after_since_is_one_changed_entry_far_smaller_than_the_tree() {
    let mux = Mux::new_for_test("workspace-delta", SurfaceOptions::default());
    let mut workspaces = Vec::new();
    for index in 0..40 {
        let created =
            mux.create_empty_workspace(Some(format!("workspace {index}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }

    // No cursor yet: the whole tree, and a cursor.
    let whole = list_since(&mux, &json!(""), &json!(0));
    assert!(whole.get("delta").is_none(), "{whole}");
    assert_eq!(whole["workspaces"].as_array().unwrap().len(), 40);
    let (epoch, seq) = (whole["epoch"].clone(), whole["seq"].clone());
    assert!(epoch.is_string() && seq.is_u64(), "{whole}");

    // Nothing changed: an empty delta.
    let same = list_since(&mux, &epoch, &seq);
    assert_eq!(same["delta"], json!(true), "{same}");
    assert_eq!(same["changed"], json!([]));
    assert_eq!(same["removed"], json!([]));
    assert_eq!(same["seq"], seq);

    assert!(mux.rename_workspace(workspaces[17], "renamed".into()));
    let delta = list_since(&mux, &epoch, &seq);
    assert_eq!(delta["delta"], json!(true), "{delta}");
    let changed = delta["changed"].as_array().unwrap();
    assert_eq!(changed.len(), 1, "{delta}");
    assert_eq!(changed[0]["id"], json!(workspaces[17]));
    assert_eq!(changed[0]["name"], json!("renamed"));
    assert_eq!(delta["removed"], json!([]));
    assert_eq!(delta["workspaces"], json!([]));
    assert!(delta.get("order").is_none() && delta.get("groups").is_none(), "{delta}");
    assert!(delta["seq"].as_u64() > seq.as_u64());
    // The entry is the one the whole tree renders.
    let tree = run(&mux, json!({"cmd": "list-workspaces"}));
    let rendered =
        tree["workspaces"].as_array().unwrap().iter().find(|w| w["id"] == changed[0]["id"]);
    assert_eq!(Some(&changed[0]), rendered);

    let tree_bytes = serde_json::to_vec(&tree).unwrap().len();
    let delta_bytes = serde_json::to_vec(&delta).unwrap().len();
    println!("one rename: delta {delta_bytes} bytes, whole tree {tree_bytes} bytes");
    assert!(delta_bytes * 10 < tree_bytes, "delta {delta_bytes} vs tree {tree_bytes}");

    // A closed workspace is a removed id, and the order says so.
    let seq = delta["seq"].clone();
    assert!(mux.close_workspace(workspaces[3]));
    let closed = list_since(&mux, &epoch, &seq);
    assert_eq!(closed["removed"], json!([workspaces[3]]), "{closed}");
    assert_eq!(closed["order"].as_array().unwrap().len(), 39);

    // Another daemon run's cursor: the whole tree again.
    let restarted = list_since(&mux, &json!("0000000000000000"), &seq);
    assert!(restarted.get("delta").is_none());
    assert_eq!(restarted["workspaces"].as_array().unwrap().len(), 39);
    mux.shutdown();
}

#[test]
fn a_list_without_since_is_byte_identical_and_the_capability_is_advertised() {
    let mux = Mux::new_for_test("workspace-delta-absent", SurfaceOptions::default());
    mux.create_empty_workspace(Some("one".into()), None, None).unwrap();
    let listed = run(&mux, json!({"cmd": "list-workspaces"}));
    let mut expected = super::super::list_workspaces_reply(&mux).unwrap();
    expected.set("lines_written_before_read", json!(0));
    assert_eq!(listed.to_string(), expected.to_string());
    let null = run(&mux, json!({"cmd": "list-workspaces", "since": null}));
    assert_eq!(null.to_string(), expected.to_string());
    let identify = run(&mux, json!({"cmd": "identify"}));
    assert!(
        identify["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|capability| capability == WORKSPACE_LIST_DELTA_CAPABILITY),
        "{identify}"
    );
    mux.shutdown();
}

fn sync(mux: &Arc<Mux>, since: Value) -> Value {
    let reply = run(mux, json!({"cmd": "list-workspaces", "since": since}));
    assert!(reply.get("sidebar_order").is_some(), "every sync reply has the order: {reply}");
    reply
}

#[test]
fn sync_never_answers_the_whole_tree_and_reads_rows_by_id_in_sidebar_order() {
    let mux = Mux::new_for_test("workspace-sync", SurfaceOptions::default());
    let mut workspaces = Vec::new();
    for index in 0..30 {
        let created =
            mux.create_empty_workspace(Some(format!("workspace {index}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }
    // No cursor: `too_old`, the cursor, the sidebar order and no rows.
    let first = sync(&mux, json!({"epoch": "", "seq": 0, "whole": false}));
    assert_eq!(first["too_old"], json!(true), "{first}");
    assert_eq!(first["workspaces"], json!([]));
    assert!(first.get("changed").is_none());
    // The first rows come with the order, in its order.
    let inline = first["rows"].as_array().unwrap();
    assert!(!inline.is_empty());
    let order = first["sidebar_order"]
        .as_array()
        .unwrap()
        .iter()
        .map(|id| id.as_u64().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(order.len(), mux.with_state(|state| state.workspaces.len()));
    for id in &workspaces {
        assert!(order.contains(id), "{id} in {order:?}");
    }
    for (row, id) in inline.iter().zip(&order) {
        assert_eq!(row["id"].as_u64(), Some(*id));
    }
    let (epoch, seq) = (first["epoch"].clone(), first["seq"].clone());

    // Rows by id, in the order asked; an id the Mac closed comes back as `closed`.
    let ask = vec![order[5], 999_999, order[0], order[1]];
    let rows = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false, "ids": ask}));
    let got = rows["rows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_u64().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(got, vec![order[5], order[0], order[1]], "{rows}");
    assert_eq!(rows["closed"], json!([999_999]));
    assert_eq!(rows["rest"], json!([]));
    // Each row is the entry the whole tree renders.
    let tree = run(&mux, json!({"cmd": "list-workspaces"}));
    for row in rows["rows"].as_array().unwrap() {
        let rendered = tree["workspaces"].as_array().unwrap().iter().find(|w| w["id"] == row["id"]);
        assert_eq!(Some(row), rendered);
    }

    // A rename past the cursor: one changed row, no `too_old`.
    assert!(mux.rename_workspace(workspaces[9], "renamed".into()));
    let delta = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false}));
    assert_eq!(delta["delta"], json!(true), "{delta}");
    let changed = delta["changed"].as_array().unwrap();
    assert_eq!(changed.len(), 1);
    assert_eq!(changed[0]["name"], json!("renamed"));
    assert_eq!(delta["stale"], json!([]));
    assert_eq!(delta["removed"], json!([]));

    // A close: a removed id, and the order without it.
    let seq = delta["seq"].clone();
    assert!(mux.close_workspace(workspaces[2]));
    let closed = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false}));
    assert_eq!(closed["removed"], json!([workspaces[2]]), "{closed}");
    assert!(!closed["sidebar_order"].as_array().unwrap().contains(&json!(workspaces[2])));

    // Another daemon run's cursor: `too_old`, never the tree.
    let other = sync(&mux, json!({"epoch": "0000000000000000", "seq": 1, "whole": false}));
    assert_eq!(other["too_old"], json!(true));
    assert_eq!(other["workspaces"], json!([]));

    let identify = run(&mux, json!({"cmd": "identify"}));
    assert!(
        identify["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c == WORKSPACE_LIST_SYNC_CAPABILITY)
    );
    mux.shutdown();
}

#[test]
fn sync_rows_and_changes_stop_at_the_byte_bound_and_name_the_rest() {
    let mux = Mux::new_for_test("workspace-sync-bound", SurfaceOptions::default());
    // Long names (a name is at most 1,024 bytes), so 64 KiB holds far fewer rows than the Mac has.
    let long = "x".repeat(900);
    let mut workspaces = Vec::new();
    for index in 0..160 {
        let created =
            mux.create_empty_workspace(Some(format!("{index} {long}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }
    let first = sync(&mux, json!({"epoch": "", "seq": 0, "whole": false}));
    let (epoch, seq) = (first["epoch"].clone(), first["seq"].clone());
    let order = first["sidebar_order"].clone();
    let rows = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false, "ids": order}));
    let taken = rows["rows"].as_array().unwrap().len();
    let rest = rows["rest"].as_array().unwrap().len();
    assert!(taken >= 1 && rest >= 1, "{taken} rows, {rest} rest");
    assert_eq!(taken + rest, order.as_array().unwrap().len());
    let bytes = serde_json::to_vec(&rows["rows"]).unwrap().len();
    assert!(bytes <= crate::workspace_delta::SYNC_ROWS_BYTES + 4096, "{bytes}");

    for (index, id) in workspaces.iter().enumerate() {
        assert!(mux.rename_workspace(*id, format!("{index} r {long}")));
    }
    let delta = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false}));
    let changed = delta["changed"].as_array().unwrap().len();
    let stale = delta["stale"].as_array().unwrap().len();
    assert!(changed >= 1 && stale >= 1, "{changed} changed, {stale} stale");
    assert!(changed + stale >= workspaces.len());
    mux.shutdown();
}

#[test]
fn a_ring_written_and_opened_again_keeps_cursors_from_before_its_last_write() {
    let directory = std::env::temp_dir().join(format!(
        "cmux-workspace-delta-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(&directory).unwrap();
    let registry = "registry-a";
    let tree = |names: &[(u64, &str)]| {
        json!({"workspaces": names.iter().map(|(id, name)| json!({"id": id, "name": name})).collect::<Vec<_>>(),
               "groups": []})
    };
    let reply = |delta: &crate::workspace_delta::WorkspaceDelta,
                 revision: &str,
                 tree: Value,
                 cursor: DeltaCursor| {
        delta
            .sync_reply(|| revision.to_string(), || Ok(tree), || Ok(vec![1, 2, 3]), &cursor, false)
            .unwrap()
    };
    let at = |epoch: &Value, seq: &Value| DeltaCursor {
        epoch: epoch.as_str().unwrap().to_string(),
        seq: seq.as_u64().unwrap(),
        whole: false,
        ids: None,
    };
    let first = {
        let delta =
            crate::workspace_delta::WorkspaceDelta::open(Some(directory.as_path()), registry);
        let first =
            reply(&delta, "r1", tree(&[(1, "a"), (2, "b"), (3, "c")]), DeltaCursor::at("", 0));
        assert_eq!(first["too_old"], json!(true));
        first
    };
    // Another run of the daemon (the Mac app restarted): the cursor holds, and the change made
    // while it was down comes as a change, not `too_old`.
    let delta = crate::workspace_delta::WorkspaceDelta::open(Some(directory.as_path()), registry);
    let after = reply(
        &delta,
        "r2",
        tree(&[(1, "a"), (2, "B"), (3, "c")]),
        at(&first["epoch"], &first["seq"]),
    );
    assert_eq!(after["delta"], json!(true), "{after}");
    assert_eq!(after["epoch"], first["epoch"]);
    let changed = after["changed"].as_array().unwrap();
    assert_eq!(changed.len(), 1);
    assert_eq!(changed[0]["name"], json!("B"));
    assert!(after["seq"].as_u64() > first["seq"].as_u64());
    // Another registry's file is not this one's.
    let other =
        crate::workspace_delta::WorkspaceDelta::open(Some(directory.as_path()), "registry-b");
    let fresh = reply(&other, "r3", tree(&[(1, "a")]), at(&first["epoch"], &first["seq"]));
    assert_eq!(fresh["too_old"], json!(true));
    let _ = std::fs::remove_dir_all(&directory);
}

#[test]
fn a_seq_given_out_after_the_last_write_is_never_given_out_again_for_another_state() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 64);
    ring.record(&[(1, 0), (2, 0)], 0);
    let written = ring.seq();
    // The state the file holds; the run goes on giving out seqs past it, then stops.
    let persisted = serde_json::to_value(ring.persisted_for_test("r", written + 10)).unwrap();
    ring.record(&[(1, 1), (2, 0)], 0);
    let lost = ring.seq();
    let restored = WorkspaceDeltaRing::restored_for_test(persisted, 64).unwrap();
    assert!(restored.seq() > written + 10);
    assert_eq!(restored.since(&cursor(&restored, lost)), None, "a cursor the file never saw");
    assert_eq!(restored.since(&cursor(&restored, written)), Some(Delta::default()));
}

/// Rows by id answer from the last tree read (the bench at 20 changes a second: a read of 1,500
/// rows rendered the whole tree once a reply): a rename that lands between two `ids` replies is
/// not in the second, whose `seq` is still the read's, and the `since` after names it, read from
/// the tree as it is now. Order and rows of one reply are of the same read.
#[test]
fn rows_by_id_answer_from_the_last_read_and_the_since_after_names_what_moved() {
    let mux = Mux::new_for_test("workspace-sync-reuse", SurfaceOptions::default());
    let mut workspaces = Vec::new();
    for index in 0..10 {
        let created =
            mux.create_empty_workspace(Some(format!("workspace {index}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }
    let first = sync(&mux, json!({"epoch": "", "seq": 0, "whole": false}));
    let (epoch, seq) = (first["epoch"].clone(), first["seq"].clone());
    let ask = json!([workspaces[3]]);
    let before = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false, "ids": ask}));
    assert!(mux.rename_workspace(workspaces[3], "renamed".into()));
    let created = mux.create_empty_workspace(Some("new".into()), None, None).unwrap().workspace;
    let reused = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false, "ids": ask}));
    assert_eq!(reused["seq"], before["seq"], "{reused}");
    assert_eq!(reused["rows"], before["rows"]);
    assert_eq!(reused["sidebar_order"], first["sidebar_order"], "the order of the same read");
    let delta = sync(&mux, json!({"epoch": epoch, "seq": seq, "whole": false}));
    assert!(delta["seq"].as_u64() > seq.as_u64(), "{delta}");
    let changed = delta["changed"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_u64().unwrap())
        .collect::<Vec<_>>();
    assert!(changed.contains(&workspaces[3]) && changed.contains(&created), "{changed:?}");
    assert!(delta["sidebar_order"].as_array().unwrap().contains(&json!(created)));
    // Rows by id after it come from that read: the rename is in them.
    let after =
        sync(&mux, json!({"epoch": epoch, "seq": delta["seq"], "whole": false, "ids": ask}));
    assert_eq!(after["seq"], delta["seq"]);
    assert_eq!(after["rows"][0]["name"], json!("renamed"));
    mux.shutdown();
}

/// Review of a69667ae: a `since` reads the sidebar order again even when the tree's revision did
/// not move (a drag may move only the order), and keeps it for the `ids` replies after it.
#[test]
fn a_since_reads_the_order_again_even_when_the_tree_did_not_move() {
    let delta = crate::workspace_delta::WorkspaceDelta::new(64);
    let tree =
        json!({"workspaces": [{"id": 1, "name": "a"}, {"id": 2, "name": "b"}], "groups": []});
    let reply = |order: Vec<u64>, since: DeltaCursor| {
        let tree = tree.clone();
        delta.sync_reply(|| "r1".to_string(), || Ok(tree), || Ok(order), &since, true).unwrap()
    };
    let first = reply(vec![1, 2], DeltaCursor::at("", 0));
    let cursor = DeltaCursor::at(first["epoch"].as_str().unwrap(), first["seq"].as_u64().unwrap());
    assert_eq!(first["sidebar_order"], json!([1, 2]));
    let moved = reply(vec![2, 1], cursor.clone());
    assert_eq!(moved["sidebar_order"], json!([2, 1]), "{moved}");
    let mut ids = cursor;
    ids.ids = Some(vec![1]);
    let rows = reply(vec![9, 9], ids);
    assert_eq!(
        rows["sidebar_order"],
        json!([2, 1]),
        "rows by id answer with the newest order kept"
    );
}

/// A paged first list (`limit`, no `after`) carries the ring's cursor, read before its rows: a
/// phone that holds the pages asks `since` it next, and a rename made while it read the pages is
/// in that delta (a cold load reads pages, never rows by id; the redesign of #77177).
#[test]
fn a_first_page_carries_the_cursor_and_a_since_from_it_names_what_changed_during_the_pages() {
    let mux = Mux::new_for_test("workspace-delta-page", SurfaceOptions::default());
    let mut workspaces = Vec::new();
    for index in 0..30 {
        let created =
            mux.create_empty_workspace(Some(format!("workspace {index}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }
    let first = run(&mux, json!({"cmd": "list-workspaces", "limit": 10}));
    let (epoch, seq) = (first["epoch"].clone(), first["seq"].clone());
    assert!(epoch.is_string() && seq.is_u64(), "{first}");
    // A later page carries none: only the start of a read is its cursor.
    let next = first["next"].as_u64().expect("a next page");
    let second = run(&mux, json!({"cmd": "list-workspaces", "limit": 10, "after": next}));
    assert!(second.get("epoch").is_none() && second.get("seq").is_none(), "{second}");
    // Renamed while the pages were read.
    assert!(mux.rename_workspace(workspaces[25], "renamed during the pages".into()));
    let delta = run(
        &mux,
        json!({"cmd": "list-workspaces",
                                 "since": {"epoch": epoch, "seq": seq, "whole": false}}),
    );
    assert_eq!(delta["delta"], json!(true), "{delta}");
    let changed = delta["changed"].as_array().unwrap();
    assert_eq!(changed.len(), 1, "{delta}");
    assert_eq!(changed[0]["name"], json!("renamed during the pages"));
}
