//! `list-workspaces-have-v1` and `list-workspaces-row-digest-v1`: a client that holds rows says
//! which, and is sent the rows that differ, whatever the daemon remembers.

use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::tests::captured_writer;
use crate::server::{Command, handle_command};
use crate::tree_wire::row_digest::visit_slots;
use std::sync::Arc;

/// A whole row of workspace `id` whose screen, panes, splits and tabs are numbered from `base`:
/// two panes in a split, one tab each. `focused_at` (102) and `unread_count` (100) are not slot
/// numbers; numbered from 100, a pane and the screen have those numbers too.
fn row(id: u64, base: u64, title: &str) -> Value {
    let (screen, split, left, right, first, second) =
        (base, base + 1, base + 2, base + 3, base + 4, base + 5);
    let tab = |surface: u64, name: &str| {
        json!({
            "surface": surface, "kind": "pty", "title": name, "short_id": "0000ac",
            "tab_resource_id": format!("tab_{id:024x}{:08x}", surface - base),
            "content_resource_id": format!("term_{id:032x}"),
            "dead": false, "cwd": "/Users/me/src", "terminal_id": format!("{surface:032x}"),
            "terminal_incarnation": format!("{:032x}", surface + 7),
            "terminal_resource_id": format!("term_{id:032x}"), "terminal_state": "running",
        })
    };
    let pane = |pane: u64, surface: u64, name: &str| {
        json!({
            "id": pane, "active_tab": 0, "focused_at": 102, "short_id": "0000ab",
            "resource_id": format!("pane_{id:024x}{:08x}", pane - base),
            "tabs": [tab(surface, name)],
        })
    };
    json!({
        "id": id, "key": format!("k{id}"), "kind": "normal", "name": format!("w{id}"),
        "resource_id": format!("ws_{id:032x}"), "unread_count": 100,
        "screens": [{
            "id": screen, "active": true, "active_pane": right, "zoomed_pane": null,
            "short_id": "0000aa",
            "layout": {
                "type": "split", "split": split, "dir": "right", "ratio": 0.5,
                "split_id": format!("split_{id:032x}"),
                "a": {"type": "leaf", "pane": left}, "b": {"type": "leaf", "pane": right},
            },
            "panes": [pane(left, first, title), pane(right, second, "zsh")],
        }],
    })
}

fn tree(rows: Vec<Value>) -> Value {
    json!({"workspace_revision": 1, "pane_revision": 1, "groups": [], "workspaces": rows})
}

/// The rows of `tree` as a phone that reads them with their digests is sent them, and the
/// `have` it sends for them.
fn held(tree: &Value) -> (Vec<Value>, Have) {
    let mut rows = tree["workspaces"].as_array().unwrap().clone();
    let mut have = Have { ids: Vec::new(), digests: String::new() };
    for row in &mut rows {
        RowShape::Slim2Stamped.apply(row);
        have.ids.push(row["id"].as_u64().unwrap());
        have.digests.push_str(row[ROW_DIGEST_FIELD].as_str().unwrap());
    }
    (rows, have)
}

/// What a client does with a `have` reply: the rows it holds, with the changed ones replaced,
/// the removed ones dropped and the renumbered ones given their slot numbers, by id.
fn merged(rows: &[Value], reply: &Value) -> HashMap<u64, Value> {
    let mut by_id = rows
        .iter()
        .map(|row| (row["id"].as_u64().unwrap(), row.clone()))
        .collect::<HashMap<_, _>>();
    for id in reply["removed"].as_array().unwrap() {
        by_id.remove(&id.as_u64().unwrap());
    }
    for row in reply["changed"].as_array().unwrap() {
        by_id.insert(row["id"].as_u64().unwrap(), row.clone());
    }
    let ends = reply["renumbered_h"].as_str().unwrap();
    assert_eq!(ends.len(), reply["renumbered"].as_array().unwrap().len() * 8);
    for (index, entry) in reply["renumbered"].as_array().unwrap().iter().enumerate() {
        let numbers = entry.as_array().unwrap();
        let row = by_id.get_mut(&numbers[0].as_u64().unwrap()).expect("a renumbered row is held");
        let mut next = numbers[1..].iter();
        visit_slots(row, &mut |slot| *slot = next.next().expect("a number for each slot").clone());
        assert!(next.next().is_none(), "a slot for each number");
        // The client cannot make a digest: it keeps the part of the row and takes the part of
        // the numbers from the reply.
        let digest = format!(
            "{}{}",
            &row[ROW_DIGEST_FIELD].as_str().unwrap()[..12],
            &ends[index * 8..index * 8 + 8]
        );
        row[ROW_DIGEST_FIELD] = json!(digest);
    }
    by_id
}

fn bytes(value: &impl serde::Serialize) -> usize {
    serde_json::to_string(value).unwrap().len()
}

/// After the Mac's daemon restarts, its cursor ring is gone and every screen, pane, split and tab
/// has a new number. A phone that held 1,004 rows was told `since_stale` and read them all again,
/// 651 to 656 KB in 13 pages on a 1.5 Mbit/s link (pair, 2026-12-14). Saying which rows it holds,
/// it is sent each row's new slot numbers and no row.
#[test]
fn a_have_after_a_restart_that_numbered_every_slot_again_carries_numbers_not_rows() {
    let before = tree((1..=1002).map(|id| row(id, 2_000 + id * 6, "vim")).collect());
    let (rows, have) = held(&before);
    // The restart: another numbering, and a daemon that remembers nothing.
    let after = tree((1..=1002).map(|id| row(id, 90_000 + (1003 - id) * 6, "vim")).collect());
    let (rows_now, _) = held(&after);
    let reply = held_reply(&after, &have, RowShape::Slim2Stamped, "e2", 1).unwrap();
    let request = json!({"cmd": "list-workspaces", "limit": 80, "have": {"ids": have.ids, "digests": have.digests}});
    eprintln!(
        "HAVE-AFTER-RESTART rows=1002 whole_list_bytes={} have_request_bytes={} have_reply_bytes={} changed={} renumbered={}",
        bytes(&rows_now),
        bytes(&request),
        bytes(&reply),
        reply["changed"].as_array().unwrap().len(),
        reply["renumbered"].as_array().unwrap().len(),
    );
    assert_eq!(reply["delta"], json!(true));
    assert_eq!(reply["held"], json!(true));
    assert_eq!((reply["epoch"].as_str(), reply["seq"].as_u64()), (Some("e2"), Some(1)));
    assert_eq!(reply["changed"], json!([]), "no row but its numbers differs");
    assert_eq!(reply["removed"], json!([]));
    assert_eq!(reply["renumbered"].as_array().unwrap().len(), 1002);
    assert!(
        bytes(&request) + bytes(&reply) < bytes(&rows_now) / 5,
        "the request and the reply are under a fifth of the list"
    );
    // The rows the client then holds are the rows the daemon has, each one whole.
    let now = merged(&rows, &reply);
    assert_eq!(now.len(), 1002);
    for row in &rows_now {
        assert_eq!(&now[&row["id"].as_u64().unwrap()], row);
    }
}

/// Only what differs is sent: a row whose title changed whole, a row the client does not hold
/// whole, an id that is gone as `removed`, and nothing for a row that is the one it holds.
#[test]
fn a_have_is_answered_with_the_rows_that_differ_and_the_ids_that_are_gone() {
    let before = tree((1..=6).map(|id| row(id, 100 + id * 6, "vim")).collect());
    let (rows, have) = held(&before);
    let mut now = (1..=7)
        .filter(|id| *id != 2)
        .map(|id| row(id, 100 + id * 6, if id == 4 { "cargo test" } else { "vim" }))
        .collect::<Vec<_>>();
    // Workspace 5 alone was numbered again.
    now[3] = row(5, 9_000, "vim");
    let after = tree(now);
    let reply = held_reply(&after, &have, RowShape::Slim2Stamped, "e", 3).unwrap();
    let ids = |key: &str| {
        reply[key]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| {
                entry.get("id").or_else(|| entry.get(0)).unwrap_or(entry).as_u64().unwrap()
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(ids("changed"), vec![4, 7], "{reply}");
    assert_eq!(ids("removed"), vec![2]);
    // Every row held whose content is the same is sent its numbers, numbered again or not.
    assert_eq!(ids("renumbered"), vec![1, 3, 5, 6]);
    assert_eq!(
        reply["renumbered"][2],
        json!([5, 9_000, 9_003, 9_001, 9_002, 9_003, 9_002, 9_004, 9_003, 9_005]),
        "the screen, its active pane, the split and its leaves, then each pane and its tab"
    );
    let (rows_now, _) = held(&after);
    let merged = merged(&rows, &reply);
    assert_eq!(merged.len(), rows_now.len());
    for row in &rows_now {
        assert_eq!(&merged[&row["id"].as_u64().unwrap()], row);
    }
    // The same rows again: nothing.
    let (_, have_now) = held(&after);
    let reply = held_reply(&after, &have_now, RowShape::Slim2Stamped, "e", 3).unwrap();
    assert_eq!((&reply["changed"], &reply["removed"]), (&json!([]), &json!([])));
    assert_eq!(reply["renumbered"].as_array().map(Vec::len), Some(6), "numbers, no rows: {reply}");
}

/// A client that holds a row's digest with other slot numbers than the daemon's (two numberings
/// that share the digest's last characters, or a client that kept old numbers) is still sent
/// the numbers: what it holds after the catch-up is the row a fresh read gives. The phone
/// attaches and sends by these numbers, so they are never taken on a digest's word.
#[test]
fn a_row_held_with_the_same_digest_and_other_numbers_is_sent_its_numbers() {
    let (old_rows, _) = held(&tree(vec![row(1, 100, "vim"), row(2, 200, "vim")]));
    let after = tree(vec![row(1, 7_000, "vim"), row(2, 8_000, "vim")]);
    let (rows_now, said_now) = held(&after);
    // The digests of the rows now, held with the numbers from before.
    let reply = held_reply(&after, &said_now, RowShape::Slim2Stamped, "e", 1).unwrap();
    assert_eq!(reply["changed"], json!([]), "{reply}");
    assert_eq!(reply["renumbered"].as_array().map(Vec::len), Some(2), "{reply}");
    let now = merged(&old_rows, &reply);
    for row in &rows_now {
        assert_eq!(&now[&row["id"].as_u64().unwrap()], row);
    }
}

/// The slot numbers are the ones at the places the capability names, and no other number. A
/// number elsewhere that changes is another row, sent whole; a number elsewhere that happens
/// to be a slot's (here `focused_at` 102 and `unread_count` 100, with the row numbered from 100)
/// stays what it is when the slots are numbered again. So a client that sets only those places
/// never holds a row the daemon does not have.
#[test]
fn a_number_outside_the_slot_places_is_part_of_the_row() {
    let before = tree(vec![row(1, 100, "vim")]);
    let (rows, have) = held(&before);
    assert!(
        rows[0][ROW_DIGEST_FIELD].as_str().is_some_and(|digest| digest.len() == ROW_DIGEST_CHARS)
    );
    let mut moved = row(1, 100, "vim");
    moved["screens"][0]["panes"][0]["focused_at"] = json!(777);
    let reply = held_reply(&tree(vec![moved]), &have, RowShape::Slim2Stamped, "e", 1).unwrap();
    assert_eq!(reply["changed"].as_array().unwrap().len(), 1, "{reply}");
    assert_eq!(reply["renumbered"], json!([]));

    let after = tree(vec![row(1, 500, "vim")]);
    let reply = held_reply(&after, &have, RowShape::Slim2Stamped, "e", 1).unwrap();
    assert_eq!(reply["changed"], json!([]), "{reply}");
    assert_eq!(reply["renumbered"].as_array().unwrap().len(), 1);
    let now = merged(&rows, &reply);
    assert_eq!(now[&1]["unread_count"], json!(100));
    assert_eq!(now[&1]["screens"][0]["panes"][0]["focused_at"], json!(102));
    assert_eq!(now[&1]["screens"][0]["panes"][0]["id"], json!(502));
    assert_eq!(now[&1], held(&after).0[0]);
}

/// A `have` whose digests do not pair with its ids is refused; a digest that is not one the
/// daemon gives is a row to send.
/// A newer peer may add fields to `have`; an older daemon ignores them (protocol skew).
#[test]
fn a_have_with_an_unknown_field_still_decodes() {
    let have: Have = serde_json::from_value(json!({
        "ids": [1], "digests": "", "future_field": {"x": 1}
    }))
    .expect("unknown fields are ignored");
    assert_eq!(have.ids, vec![1]);
}

#[test]
fn a_have_that_does_not_add_up_is_refused_or_answered_whole() {
    let after = tree(vec![row(1, 100, "vim"), row(2, 200, "vim")]);
    let short = Have { ids: vec![1, 2], digests: "abc".into() };
    let error = held_reply(&after, &short, RowShape::Slim2Stamped, "e", 1).unwrap_err();
    assert!(error.to_string().starts_with("bad request"), "{error}");
    let unknown = Have { ids: vec![1, 2], digests: "x".repeat(2 * ROW_DIGEST_CHARS) };
    let reply = held_reply(&after, &unknown, RowShape::Slim2Stamped, "e", 1).unwrap();
    assert_eq!(reply["changed"].as_array().unwrap().len(), 2);
}

/// A digest held for a row that is not the daemon's row of that id is a row to send whole,
/// never numbers for it: the digest of an older version of the row, and the digest of another
/// row (what a client that mixed its rows up, or two rows that shared a digest, would say).
/// An id the daemon does not have is `removed`, and a row the client did not name comes whole.
#[test]
fn a_held_digest_that_is_not_the_rows_is_answered_with_the_row() {
    let before = tree(vec![row(1, 100, "vim"), row(2, 200, "vim"), row(3, 300, "vim")]);
    let (rows, _) = held(&before);
    let digest = |at: usize| rows[at][ROW_DIGEST_FIELD].as_str().unwrap().to_string();
    // Row 1 says row 2's digest, row 2 says its own from before its title changed, and row 9
    // is no row; row 3 is not named.
    let mixed = Have { ids: vec![1, 2, 9], digests: [digest(1), digest(1), digest(0)].concat() };
    let after = tree(vec![row(1, 5_000, "vim"), row(2, 5_100, "cargo test"), row(3, 5_200, "vim")]);
    let reply = held_reply(&after, &mixed, RowShape::Slim2Stamped, "e", 2).unwrap();
    let ids = |key: &str| {
        reply[key]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e.get("id").unwrap_or(e).as_u64().unwrap())
            .collect::<Vec<_>>()
    };
    assert_eq!(ids("changed"), vec![1, 2, 3], "{reply}");
    assert_eq!(ids("removed"), vec![9]);
    assert_eq!(reply["renumbered"], json!([]), "no numbers for a row whose digest is another's");
    let (rows_now, _) = held(&after);
    assert_eq!(reply["changed"], json!(rows_now), "each as a fresh read gives it");
    // The same ids with their own digests: numbers only.
    let reply = held_reply(
        &after,
        &Have { ids: vec![1, 3], digests: [digest(0), digest(2)].concat() },
        RowShape::Slim2Stamped,
        "e",
        2,
    )
    .unwrap();
    assert_eq!(reply["renumbered"].as_array().map(Vec::len), Some(2), "{reply}");
    assert_eq!(reply["changed"].as_array().map(Vec::len), Some(1), "row 2, not named");
}

/// Through the daemon: a connection that declared the digest reads rows with `h`, asks with
/// `have` and is answered a catch-up with a cursor that its next `since` continues from; a
/// connection that did not declare it is told `since_stale`.
#[cfg(unix)]
#[test]
fn a_connection_that_reads_digests_catches_up_by_what_it_holds() {
    let mux = Mux::new_for_test("list-have", SurfaceOptions::default());
    for name in ["one", "two", "three"] {
        mux.new_workspace(Some(name.to_string()), Some((80, 24))).unwrap();
    }
    let connect = |capabilities: Value| {
        let (writer, _) = captured_writer();
        let client = mux
            .control_clients()
            .register(crate::server::client_registry::ClientTransport::Unix, writer.clone());
        let ask = move |mux: &Arc<Mux>, request: Value| {
            let command: Command = serde_json::from_value(request).unwrap();
            handle_command(mux, client, command, &writer)
        };
        ask(&mux, json!({"cmd": "set-client-info", "name": "iPhone", "kind": "ios", "capabilities": capabilities}))
            .unwrap();
        ask
    };
    let phone = connect(json!([
        "list-workspaces-slim-v1",
        "list-workspaces-slim-v2",
        "list-workspaces-row-digest-v1",
        "list-workspaces-snapshot-v1",
    ]));
    let page =
        phone(&mux, json!({"cmd": "list-workspaces", "limit": 80, "snapshot": true})).unwrap();
    let rows = page["workspaces"].as_array().unwrap();
    assert!(rows.len() >= 3, "{page}");
    let mut have = json!({"ids": [], "digests": ""});
    let mut digests = String::new();
    for row in rows {
        let digest = row[ROW_DIGEST_FIELD].as_str().expect("each row carries its digest");
        assert_eq!(digest, crate::tree_wire::row_digest::row_digest(row), "of the row as sent");
        digests.push_str(digest);
        have["ids"].as_array_mut().unwrap().push(row["id"].clone());
    }
    have["digests"] = json!(digests);
    let reply = phone(&mux, json!({"cmd": "list-workspaces", "limit": 80, "have": have})).unwrap();
    assert_eq!(reply["delta"], json!(true), "{reply}");
    assert_eq!(reply["held"], json!(true));
    assert_eq!((&reply["changed"], &reply["removed"]), (&json!([]), &json!([])), "{reply}");
    assert_eq!(reply["renumbered"].as_array().map(Vec::len), Some(rows.len()), "{reply}");
    assert_eq!(reply["order"].as_array().map(Vec::len), Some(rows.len()), "the sidebar order");
    assert!(reply["tree_revision"].is_string() && reply["groups"].is_array());
    // Its cursor is this run's: the next catch-up is asked from it.
    let cursor = json!({"epoch": reply["epoch"], "seq": reply["seq"]});
    assert!(mux.rename_workspace(rows[0]["id"].as_u64().unwrap(), "renamed".into()));
    let next =
        phone(&mux, json!({"cmd": "list-workspaces", "limit": 80, "since": cursor})).unwrap();
    assert_eq!(next["delta"], json!(true), "{next}");
    assert_eq!(next["changed"].as_array().map(Vec::len), Some(1), "{next}");
    assert!(next["changed"][0][ROW_DIGEST_FIELD].is_string(), "a changed row carries its digest");
    // And a `have` of the rows before the rename is that one row.
    let reply = phone(&mux, json!({"cmd": "list-workspaces", "limit": 80, "have": have})).unwrap();
    assert_eq!(reply["changed"].as_array().map(Vec::len), Some(1), "{reply}");

    // A connection that reads no digests holds none to send.
    let older = connect(json!(["list-workspaces-slim-v1", "list-workspaces-slim-v2"]));
    let page = older(&mux, json!({"cmd": "list-workspaces", "limit": 80})).unwrap();
    assert!(page["workspaces"][0].get(ROW_DIGEST_FIELD).is_none(), "{page}");
    let reply = older(&mux, json!({"cmd": "list-workspaces", "limit": 80, "have": have})).unwrap();
    assert_eq!(reply["since_stale"], json!(true), "{reply}");
    let bad = older(
        &mux,
        json!({"cmd": "list-workspaces", "limit": 80, "have": {"ids": [1], "digests": ""}}),
    );
    assert!(bad.unwrap_err().to_string().starts_with("bad request"));
    assert!(
        crate::server::capabilities::identify_capabilities(&mux)
            .contains(&"list-workspaces-have-v1")
    );
    mux.shutdown();
}

/// The slot places and their order, as a client sets them: the phone's test
/// `theSlotPlacesAreTheDaemons` (cmux-next-ios `WorkspaceListHeldTests.swift`) reads the same two
/// rows. The capability's name fixes them: another place is another capability.
#[test]
fn the_slot_places_are_the_ones_a_client_sets() {
    let before: Value = serde_json::from_str(SLOTS_BEFORE).unwrap();
    let after: Value = serde_json::from_str(SLOTS_AFTER).unwrap();
    assert_eq!(crate::tree_wire::row_digest::slots(&before), (1..=20).collect::<Vec<u64>>());
    let mut set = before.clone();
    visit_slots(&mut set, &mut |slot| *slot = json!(slot.as_u64().unwrap() + 100));
    assert_eq!(set, after);
    // Numbered again, it is the same row to a `have`.
    let (mut held, mut now) = (before, after);
    crate::tree_wire::row_digest::stamp(&mut held);
    crate::tree_wire::row_digest::stamp(&mut now);
    let (held, now) =
        (held[ROW_DIGEST_FIELD].as_str().unwrap(), now[ROW_DIGEST_FIELD].as_str().unwrap());
    assert_eq!(held[..12], now[..12]);
    assert_ne!(held[12..], now[12..]);
}

const SLOTS_BEFORE: &str = r#"{"id":9,"h":"x","unread_count":3,"screens":[{"id":1,"active":true,"active_pane":2,"zoomed_pane":3,"layout":{"type":"split","split":4,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":5},"b":{"type":"stack","panes":[6,7],"expanded":8}},"columns":[{"id":9,"layout":{"type":"leaf","pane":10},"rows":[{"id":11,"layout":{"type":"leaf","pane":12}}]}],"panes":[{"id":13,"active_tab":0,"focused_at":13,"tabs":[{"surface":14,"kind":"pty","title":"a"},{"surface":15,"kind":"pty"}]},{"id":16,"tabs":[]}]},{"id":17,"active_pane":18,"zoomed_pane":null,"layout":null,"panes":[{"id":19,"tabs":[{"surface":20}]}]}]}"#;
const SLOTS_AFTER: &str = r#"{"id":9,"h":"x","unread_count":3,"screens":[{"id":101,"active":true,"active_pane":102,"zoomed_pane":103,"layout":{"type":"split","split":104,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":105},"b":{"type":"stack","panes":[106,107],"expanded":108}},"columns":[{"id":109,"layout":{"type":"leaf","pane":110},"rows":[{"id":111,"layout":{"type":"leaf","pane":112}}]}],"panes":[{"id":113,"active_tab":0,"focused_at":13,"tabs":[{"surface":114,"kind":"pty","title":"a"},{"surface":115,"kind":"pty"}]},{"id":116,"tabs":[]}]},{"id":117,"active_pane":118,"zoomed_pane":null,"layout":null,"panes":[{"id":119,"tabs":[{"surface":120}]}]}]}"#;
