//! `workspace-list-delta-v1`: the ring of changed ids, and a daemon that answers one rename with
//! one entry.

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::{Command, handle_command};
use crate::tree_wire::tree_json::RowShape;
use cmux_json::JsonSet as _;

fn cursor(ring: &WorkspaceDeltaRing, seq: u64) -> DeltaCursor {
    DeltaCursor { epoch: ring.epoch().to_string(), seq }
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
fn the_ring_wraps_and_a_cursor_older_than_it_gets_none() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 4);
    let base = ring.record(&[(1, 0), (2, 0)], 0);
    // Six one-id changes into a ring of four ids: the two oldest seqs leave it.
    for round in 1..=6u64 {
        ring.record(&[(1, round), (2, 0)], 0);
    }
    assert_eq!(ring.seq(), base + 6);
    assert_eq!(ring.since(&cursor(&ring, base)), None, "older than the ring");
    assert_eq!(ring.since(&cursor(&ring, base + 1)), None, "still older than the ring");
    let delta = ring.since(&cursor(&ring, base + 2)).unwrap();
    assert_eq!(ids(&delta), vec![1]);
}

/// One read that finds more ids changed than the ring holds (a phone that was away while most
/// of a busy Mac's rows changed) is still answered to the cursor right before it: the newest
/// batch stays whatever its size. Before, it left the ring in the read that made it, the
/// cursor was `since_stale`, and the phone read the whole list again.
#[test]
fn one_batch_larger_than_the_ring_stays_for_the_cursor_before_it() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 4);
    ring.record(&[(1, 0), (2, 0)], 0);
    ring.record(&[(1, 1), (2, 0)], 0);
    let before = ring.seq();
    ring.record(&[(1, 99), (2, 99), (3, 99), (4, 99), (5, 99)], 0);
    let delta = ring.since(&cursor(&ring, before)).expect("the cursor before the batch");
    assert_eq!(ids(&delta), vec![1, 2, 3, 4, 5]);
    assert_eq!(ring.since(&cursor(&ring, before - 1)), None, "older seqs left the ring");
    assert_eq!(ring.since(&cursor(&ring, ring.seq())), Some(Delta::default()));
    // The next change takes its place: the ring is back within its capacity.
    let large = ring.seq();
    ring.record(&[(1, 100), (2, 99), (3, 99), (4, 99), (5, 99)], 0);
    assert_eq!(ring.held(), 1);
    assert_eq!(ring.since(&cursor(&ring, before)), None);
    assert_eq!(ids(&ring.since(&cursor(&ring, large)).unwrap()), vec![1]);
}

#[test]
fn another_epoch_or_a_seq_never_given_gets_none() {
    let mut ring = WorkspaceDeltaRing::new("e".into(), 8);
    let base = ring.record(&[(1, 0)], 0);
    assert_eq!(ring.since(&DeltaCursor { epoch: "other".into(), seq: base }), None);
    assert_eq!(ring.since(&cursor(&ring, base + 1)), None, "a seq from the future");
}

/// A held list snapshot pins the cursor its first page gave: a change bigger than the ring, and
/// many after it, stay answerable from that cursor; with no pin the big change stays only while it is the newest batch.
#[test]
fn a_pinned_cursor_stays_answerable_past_the_rings_capacity() {
    let tree = |round: u64| (1..=20u64).map(|id| (id, round)).collect::<Vec<_>>();
    let mut ring = WorkspaceDeltaRing::new("e".into(), 4).with_pinned_capacity(100);
    let base = ring.record(&tree(0), 0);
    // Twenty ids at once into a ring of four, then one-id changes: all held past the pin.
    ring.record_pinned(&tree(1), 0, Some(base));
    let mut rows = tree(1);
    for round in 2..=5u64 {
        rows[0].1 = round;
        ring.record_pinned(&rows, 0, Some(base));
    }
    let delta = ring.since(&cursor(&ring, base)).expect("the pinned cursor is answered");
    assert_eq!(delta.ids.len(), 20);
    assert_eq!(ring.held(), 24);
    // A later cursor is answered too, with only what came after it.
    assert_eq!(ids(&ring.since(&cursor(&ring, base + 1)).unwrap()), vec![1]);

    // The pin is gone (its snapshot was released): the next change trims the ring to its
    // capacity, and the old cursor is older than the ring again.
    rows[1].1 = 9;
    ring.record_pinned(&rows, 0, None);
    assert!(ring.held() <= 4, "held {}", ring.held());
    assert_eq!(ring.since(&cursor(&ring, base)), None);
    assert_eq!(ids(&ring.since(&cursor(&ring, ring.seq() - 1)).unwrap()), vec![2]);

    // The same changes with no pin at all: the big change is the newest batch, so it stays for
    // the cursor just before it; the change after it pushes it out.
    let mut unpinned = WorkspaceDeltaRing::new("e".into(), 4).with_pinned_capacity(100);
    let base = unpinned.record(&tree(0), 0);
    unpinned.record(&tree(1), 0);
    assert_eq!(unpinned.since(&cursor(&unpinned, base)).map(|delta| delta.ids.len()), Some(20));
    let mut rows = tree(1);
    rows[0].1 = 2;
    unpinned.record(&rows, 0);
    assert_eq!(unpinned.since(&cursor(&unpinned, base)), None);
}

/// Past the pinned capacity the oldest seqs leave even while pinned: the pinned cursor is then
/// older than the ring (`since_stale`), and the ring's memory stays bounded.
#[test]
fn a_pinned_ring_is_bounded_and_says_stale_past_its_bound() {
    let tree = |round: u64| (1..=10u64).map(|id| (id, round)).collect::<Vec<_>>();
    let mut ring = WorkspaceDeltaRing::new("e".into(), 4).with_pinned_capacity(25);
    let base = ring.record(&tree(0), 0);
    ring.record_pinned(&tree(1), 0, Some(base));
    ring.record_pinned(&tree(2), 0, Some(base));
    assert!(ring.since(&cursor(&ring, base)).is_some(), "20 ids: within the bound of 25");
    ring.record_pinned(&tree(3), 0, Some(base));
    assert!(ring.held() <= 25, "held {}", ring.held());
    assert_eq!(ring.since(&cursor(&ring, base)), None, "30 ids: past the bound");
    // A newer pinned cursor is still answered from what stayed.
    assert_eq!(ring.since(&cursor(&ring, ring.seq() - 1)).map(|delta| delta.ids.len()), Some(10));
    for round in 4..=40u64 {
        ring.record_pinned(&tree(round), 0, Some(base));
        assert!(ring.held() <= 25, "held {} at round {round}", ring.held());
    }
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

/// A phone that holds a list and a cursor asks `since` with `limit` for its next list (a
/// refresh on a live channel, or the first list of a new one after its link dropped). More
/// rows changed meanwhile than the ring holds (300 of 400, the ring holds 256 ids): the answer
/// is still a delta of those rows, a fraction of the tree, not `since_stale` and the whole
/// list read again. A cursor two such batches back is past the ring and is stale.
#[test]
fn a_reader_that_asks_since_for_each_list_gets_a_delta_past_the_rings_capacity() {
    let mux = Mux::new_for_test("workspace-delta-large-batch", SurfaceOptions::default());
    let mut workspaces = Vec::new();
    for index in 0..400 {
        let created =
            mux.create_empty_workspace(Some(format!("workspace {index}")), None, None).unwrap();
        workspaces.push(created.workspace);
    }
    let catch_up = |epoch: &Value, seq: &Value| {
        run(
            &mux,
            json!({"cmd": "list-workspaces", "limit": 100_000, "since": {"epoch": epoch, "seq": seq}}),
        )
    };
    let whole = list_since(&mux, &json!(""), &json!(0));
    let (epoch, first) = (whole["epoch"].clone(), whole["seq"].clone());
    let changes = 300;
    assert!(changes > crate::workspace_delta::WORKSPACE_DELTA_RING_IDS);

    for (index, id) in workspaces.iter().take(changes).enumerate() {
        assert!(mux.rename_workspace(*id, format!("renamed {index}")));
    }
    let delta = catch_up(&epoch, &first);
    assert_eq!(delta.get("since_stale"), None, "stale after one large batch: {delta}");
    assert_eq!(delta["delta"], json!(true), "{delta}");
    assert_eq!(delta["changed"].as_array().unwrap().len(), changes);
    assert!(delta["tree_revision"].is_string(), "the reader holds a revision after it: {delta}");
    let tree_bytes =
        serde_json::to_vec(&run(&mux, json!({"cmd": "list-workspaces"}))).unwrap().len();
    let delta_bytes = serde_json::to_vec(&delta).unwrap().len();
    println!("300 of 400 renamed: delta {delta_bytes} bytes, whole tree {tree_bytes} bytes");
    assert!(delta_bytes < tree_bytes, "delta {delta_bytes} vs tree {tree_bytes}");

    // One rename later, from the cursor that reply gave: one row.
    let second = delta["seq"].clone();
    assert!(mux.rename_workspace(workspaces[399], "last".into()));
    let one = catch_up(&epoch, &second);
    assert_eq!(one["changed"].as_array().unwrap().len(), 1, "{one}");
    // A cursor no snapshot's pages gave gets the sidebar order each time (about 6 bytes a row):
    // the reader's rows are in the Mac's order after every catch-up.
    assert_eq!(one["order"].as_array().map(Vec::len), Some(400), "{one}");

    // The first cursor is now two batches back, the large one gone from the ring: stale, and
    // never the whole tree in one reply.
    let stale = catch_up(&epoch, &first);
    assert_eq!(stale["since_stale"], json!(true), "{stale}");
    assert_eq!(stale["workspaces"], json!([]));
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

/// A whole row as the tree renders it: slim fields (`name`, a tab's `title`) and fields the slim
/// row leaves out (a tab's `terminal_state` and `size`).
fn restored_row(id: u64, name: &str, state: &str, cols: u64) -> Value {
    json!({
        "id": id, "key": format!("k{id}"), "name": name,
        "screens": [{"id": id * 10, "active": true, "panes": [{"id": id * 100, "active_tab": 0, "tabs": [{
            "surface": id * 1000, "kind": "terminal", "title": "zsh", "dead": false,
            "terminal_state": state, "size": {"cols": cols, "rows": 40},
            "supports_clear_history_key_fallback": cols > 0,
        }]}]}],
    })
}

fn restored_tree(rows: Vec<Value>) -> Value {
    json!({"workspace_revision": 1, "pane_revision": 1, "groups": [], "workspaces": rows})
}

/// A phone reads slim rows. After a snapshot's pages, its catch-up carries the rows whose slim
/// row changed, not every row the tree renders differently: after the Mac's daemon restarted,
/// each restored terminal's state and size settled after the pages were cut, and the catch-up
/// sent the phone 180 to 258 KB of rows it held already, 18 to 46 s on a slow link (2026-12-13).
#[test]
fn a_slim_catch_up_leaves_out_rows_that_changed_only_outside_the_slim_row() {
    let delta = crate::workspace_delta::WorkspaceDelta::new(256);
    let before = restored_tree((1..=300).map(|id| restored_row(id, "w", "adopting", 0)).collect());
    let (cursor, _pin) = delta.pinned_cursor(|| "r1".to_string(), || Ok(before.clone())).unwrap();
    // Every terminal settles (state and size: not in the slim row); one workspace is renamed.
    let after = restored_tree(
        (1..=300)
            .map(|id| restored_row(id, if id == 7 { "renamed" } else { "w" }, "running", 80))
            .collect(),
    );
    let ask = |slim: bool| {
        let rows = if slim { RowShape::Slim } else { RowShape::Full };
        delta
            .reply_or_stale(|| "r2".to_string(), || Ok(after.clone()), &cursor, true, rows)
            .unwrap()
    };
    let whole = ask(false);
    assert_eq!(whole["changed"].as_array().map(Vec::len), Some(300), "a full-row reader gets each");
    let slim = ask(true);
    assert_eq!(slim["delta"], json!(true), "{slim}");
    let changed = slim["changed"].as_array().unwrap();
    println!(
        "SLIM-CATCH-UP rows=300 whole_bytes={} slim_reader_bytes={} slim_reader_rows={}",
        whole.to_string().len(),
        slim.to_string().len(),
        changed.len()
    );
    assert_eq!(changed.iter().map(|row| row["id"].as_u64().unwrap()).collect::<Vec<_>>(), [7]);
    assert_eq!(slim["removed"], json!([]));
    // The cursor moves all the same: the next catch-up starts past these changes.
    assert_eq!(slim["seq"], whole["seq"]);
}

/// A row that comes or goes is a slim change, whatever its fields.
#[test]
fn a_slim_catch_up_still_carries_rows_that_came_or_went() {
    let delta = crate::workspace_delta::WorkspaceDelta::new(256);
    let before = restored_tree((1..=5).map(|id| restored_row(id, "w", "running", 80)).collect());
    let (cursor, _pin) = delta.pinned_cursor(|| "r1".to_string(), || Ok(before.clone())).unwrap();
    let after = restored_tree(
        [1, 2, 4, 5, 6].into_iter().map(|id| restored_row(id, "w", "running", 80)).collect(),
    );
    let slim = delta
        .reply_or_stale(|| "r2".to_string(), || Ok(after.clone()), &cursor, true, RowShape::Slim)
        .unwrap();
    assert_eq!(slim["changed"].as_array().unwrap().len(), 1, "{slim}");
    assert_eq!(slim["changed"][0]["id"], json!(6));
    assert_eq!(slim["removed"], json!([3]));
}

/// A restored workspace's row as the daemon lists it (fleet capture, 2026-12-13): its one tab
/// parked (`started` false: dead, `relaunch.on_show`, no terminal identity) or started.
fn lazy_row(id: u64, started: bool) -> Value {
    let terminal = |value: String| if started { json!(value) } else { Value::Null };
    let mut tab = json!({
        "surface": id * 1000, "kind": "pty", "title": "", "short_id": "0000ac",
        "tab_resource_id": format!("tab_{id:032x}"),
        "content_resource_id": format!("term_{id:032x}"),
        "dead": !started,
        "terminal_id": terminal(format!("{id:032x}")),
        "terminal_incarnation": terminal(format!("{:032x}", id + 7)),
        "terminal_resource_id": terminal(format!("term_{id:032x}")),
        "supports_clear_history_key_fallback": started,
    });
    let state = if started {
        json!({"relaunch": null, "cwd": "/Users/me/src", "terminal_state": "running",
               "size": {"cols": 80, "rows": 24}, "end": null})
    } else {
        json!({"relaunch": {"cwd": "/Users/me/src", "on_show": true}, "cwd": null,
               "terminal_state": "exited", "size": null,
               "end": {"detail": "not-started-until-shown", "kind": "host_lost", "reason": "other"}})
    };
    for (key, value) in state.as_object().unwrap() {
        tab[key.as_str()] = value.clone();
    }
    let pane = json!({
        "id": id * 100, "active_tab": 0, "focused_at": 0, "short_id": "0000ab",
        "resource_id": format!("pane_{id:032x}"), "tabs": [tab],
    });
    let screen = json!({
        "id": id * 10, "active": true, "active_pane": id * 100, "short_id": "0000aa",
        "layout": {"pane": id * 100, "type": "leaf"}, "panes": [pane],
    });
    json!({
        "id": id, "key": format!("k{id}"), "kind": "normal", "name": format!("w{id}"),
        "resource_id": format!("ws_{id:032x}"), "unread_count": 0, "screens": [screen],
    })
}

/// After the Mac's daemon restarts, its terminals are parked and start when shown. A third of
/// 1,002 workspaces started theirs while a phone read the list, and its catch-up was those 334
/// rows again, 249 KB (fleet capture) to 258 KB (shaped pair), 18 to 46 s on a slow link. A
/// reader of the second slim row (`list-workspaces-slim-v2`) holds no terminal identity and
/// reads a parked tab as the tab it becomes, so those starts change no row of its.
#[test]
fn a_slim_v2_catch_up_after_a_restart_and_334_lazy_starts_is_under_1_kb() {
    let delta = crate::workspace_delta::WorkspaceDelta::new(256);
    let before = restored_tree((1..=1002).map(|id| lazy_row(id, false)).collect());
    let (cursor, _pin) = delta.pinned_cursor(|| "r1".to_string(), || Ok(before.clone())).unwrap();
    let after = restored_tree((1..=1002).map(|id| lazy_row(id, id % 3 == 0)).collect());
    let ask = |rows: RowShape| {
        let mut reply = delta
            .reply_or_stale(|| "r2".to_string(), || Ok(after.clone()), &cursor, true, rows)
            .unwrap();
        for row in reply["changed"].as_array_mut().into_iter().flatten() {
            rows.apply(row);
        }
        reply
    };
    // An older phone (`list-workspaces-slim-v1`) is answered as before: each started row.
    let v1 = ask(RowShape::Slim);
    assert_eq!(v1["changed"].as_array().map(Vec::len), Some(334), "the first slim row's reader");
    assert!(v1["changed"][0]["screens"][0]["panes"][0]["tabs"][0]["terminal_id"].is_string());
    let v2 = ask(RowShape::Slim2);
    println!(
        "SLIM-V2-CATCH-UP rows=1002 started=334 v1_bytes={} v2_bytes={} v2_rows={}",
        v1.to_string().len(),
        v2.to_string().len(),
        v2["changed"].as_array().map_or(0, Vec::len)
    );
    assert_eq!(v2["delta"], json!(true), "{v2}");
    assert_eq!(v2["changed"], json!([]), "a start changes no second slim row");
    assert!(v2.to_string().len() < 1024, "{} bytes", v2.to_string().len());
    assert_eq!(v2["seq"], v1["seq"], "the cursor moves all the same");
}

/// What the second slim row says, and that it still carries a change the phone draws.
#[test]
fn the_second_slim_row_reads_a_parked_tab_as_the_tab_it_becomes() {
    let shaped = |started: bool, shape: RowShape| {
        let mut row = lazy_row(3, started);
        shape.apply(&mut row);
        row
    };
    let parked = shaped(false, RowShape::Slim2);
    assert_eq!(parked, shaped(true, RowShape::Slim2), "parked and started read the same");
    let tab = &parked["screens"][0]["panes"][0]["tabs"][0];
    assert_eq!(tab["cwd"], json!("/Users/me/src"), "its kept folder");
    for gone in [
        "dead",
        "relaunch",
        "terminal_id",
        "terminal_incarnation",
        "terminal_resource_id",
        "short_id",
        "content_resource_id",
    ] {
        assert!(tab.get(gone).is_none(), "{gone} is not in the second slim row: {tab}");
    }
    assert_eq!(
        tab["tab_resource_id"],
        json!(format!("tab_{:032x}", 3)),
        "the tab names its terminal"
    );
    // The first slim row is what it was.
    let v1 = shaped(false, RowShape::Slim);
    let tab = &v1["screens"][0]["panes"][0]["tabs"][0];
    assert_eq!(tab["dead"], json!(true));
    assert_eq!(tab["relaunch"], json!({"cwd": "/Users/me/src", "on_show": true}));
    assert_eq!(tab["content_resource_id"], json!(format!("term_{:032x}", 3)));
    let v1 = shaped(true, RowShape::Slim);
    assert!(v1["screens"][0]["panes"][0]["tabs"][0]["terminal_id"].is_string());

    // A tab that ended and is not parked stays dead, and a rename is still a change.
    let delta = crate::workspace_delta::WorkspaceDelta::new(256);
    let before = restored_tree((1..=4).map(|id| lazy_row(id, true)).collect());
    let (cursor, _pin) = delta.pinned_cursor(|| "r1".to_string(), || Ok(before.clone())).unwrap();
    let mut ended = lazy_row(2, false);
    ended["screens"][0]["panes"][0]["tabs"][0]["relaunch"] = json!({"cwd": "/Users/me/src"});
    let mut renamed = lazy_row(4, true);
    renamed["name"] = json!("renamed");
    let after = restored_tree(vec![lazy_row(1, true), ended.clone(), lazy_row(3, true), renamed]);
    let reply = delta
        .reply_or_stale(|| "r2".to_string(), || Ok(after.clone()), &cursor, true, RowShape::Slim2)
        .unwrap();
    let ids = reply["changed"].as_array().unwrap().iter().map(|row| row["id"].as_u64().unwrap());
    assert_eq!(ids.collect::<Vec<_>>(), [2, 4]);
    RowShape::Slim2.apply(&mut ended);
    assert_eq!(
        ended["screens"][0]["panes"][0]["tabs"][0]["dead"],
        json!(true),
        "ended, not parked"
    );
}

/// `set-client-info`: the second slim row wins when a connection declares both, so a phone
/// declares both and a daemon that knows only the first answers the first.
#[test]
fn declaring_the_second_slim_row_wins_over_the_first() {
    let mux = Mux::new_for_test("slim-v2-declared", SurfaceOptions::default());
    for (capabilities, shape) in [
        (json!(["list-workspaces-slim-v1", "list-workspaces-slim-v2"]), RowShape::Slim2),
        (json!(["list-workspaces-slim-v2"]), RowShape::Slim2),
        (json!(["list-workspaces-slim-v1"]), RowShape::Slim),
        (json!(["list-workspaces-omit-empty-v1"]), RowShape::OmitEmpty),
        (json!([]), RowShape::Full),
    ] {
        let (writer, _) = captured_writer();
        let client = mux
            .control_clients()
            .register(crate::server::client_registry::ClientTransport::Unix, writer.clone());
        let command: Command = serde_json::from_value(json!({
            "cmd": "set-client-info", "name": "iPhone", "kind": "ios", "capabilities": capabilities,
        }))
        .unwrap();
        handle_command(&mux, client, command, &writer).unwrap();
        assert_eq!(writer.row_shape(), shape, "{capabilities}");
    }
    let listed = crate::server::capabilities::identify_capabilities(&mux);
    assert!(listed.contains(&"list-workspaces-slim-v2") && listed.contains(&"terminal-by-tab-v1"));
    mux.shutdown();
}
