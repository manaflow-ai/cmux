//! The store on fixed cases: the Mac's order, Needs You, folds, the two
//! lanes, coalescing, retargeting, disk and sign-out.

use crate::common;

use cmux_layout_reducer::sidebar_doc::{GroupPatch, Op, machine_section_id};
use cmux_mobile_workspaces_list::plan::RowKind;
use cmux_mobile_workspaces_list::store::{MacState, ViewOptions, WorkspacesList};
use common::*;

fn live_store(macs: &[&FakeMac]) -> WorkspacesList {
    let store = WorkspacesList::in_memory();
    store.set_macs(macs.iter().map(|mac| mac.info(MacState::Live)).collect());
    for mac in macs {
        assert!(store.load_doc(&mac.mac, &mac.sidebar_get()).ok);
        send_rows(&store, mac);
    }
    store.prepare();
    store
}

/// What the list shows once the main thread took every waiting frame.
fn shown(store: &WorkspacesList) -> Vec<String> {
    while store.take_frame().is_some() {}
    describe(&store.shown().plan)
}

fn expect(store: &WorkspacesList, macs: &[&FakeMac], folds: &mut OracleFolds) {
    let pairs: Vec<(&FakeMac, MacState)> = macs.iter().map(|mac| (*mac, MacState::Live)).collect();
    assert_eq!(shown(store), oracle(&pairs, folds));
    assert_eq!(describe(&store.rebuild()), shown(store), "incremental plan = plan from scratch");
}

#[test]
fn the_list_is_the_macs_sidebar_order() {
    let mac = FakeMac::new("m1", "S1", 3, 2, 2, 1);
    let store = live_store(&[&mac]);
    let screen = Screen::start(&store);
    assert_eq!(
        shown(&store),
        vec![
            "[pinned]",
            "title pinned",
            "m1-k1",
            "[workspaces]",
            "title workspaces",
            "m1-k2",
            "m1-k3",
            "Group 0 (2)",
            "  m1-k4",
            "  m1-k5",
            "Group 1 (2)",
            "  m1-k6",
            "  m1-k7",
        ]
    );
    expect(&store, &[&mac], &mut OracleFolds::new());
    screen.assert_fresh(&store);
}

#[test]
fn a_mac_reorder_is_one_animated_move() {
    let mut mac = FakeMac::new("m1", "S1", 5, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    // The Mac drags its fourth row to the top.
    let item = mac.item_of(&mac.live[3].clone());
    let to = mac.top_target(0);
    assert!(mac.apply(vec![Op::Move { items: vec![item], to }]));
    deliver(&store, &mut mac);
    store.prepare();
    let frame = store.take_frame().expect("a frame");
    assert_eq!(frame.structure.moved_items.len(), 1, "{:?}", frame.structure);
    assert_eq!(frame.structure.len(), 1);
    assert!(frame.values.is_empty(), "nothing changed in place");
    screen.apply(&store, &frame);
    assert_eq!(&shown(&store)[1..], ["m1-k4", "m1-k1", "m1-k2", "m1-k3", "m1-k5"]);
    expect(&store, &[&mac], &mut OracleFolds::new());
}

#[test]
fn a_value_change_is_in_place_and_not_animated() {
    let mut mac = FakeMac::new("m1", "S1", 4, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    let ws = mac.ws_mut(2).unwrap();
    ws.title = "renamed".into();
    ws.shape = 1;
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    let frame = store.take_frame().expect("a frame");
    assert!(frame.structure.is_empty(), "a value change moves nothing: {:?}", frame.structure);
    assert_eq!(frame.values.len(), 1);
    assert!(frame.values[0].height_changed, "a new shape measures again");
    screen.apply(&store, &frame);
    screen.assert_fresh(&store);
    // The same value again: no frame at all.
    store.upsert_rows("m1", vec![mac.live[2].input()]);
    store.prepare();
    assert!(store.take_frame().is_none());
}

#[test]
fn a_row_closed_before_its_frame_keeps_its_value_until_the_delete_shows() {
    // Found by the stream property: a row's value changes and is planned,
    // then the row closes before the main thread takes that frame. The
    // frame still lists the row, so its cell still needs a value.
    let mut mac = FakeMac::new("m1", "S1", 4, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    let ws = mac.ws_mut(1).unwrap();
    ws.shape = 2;
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    let closed = mac.close(1).unwrap();
    store.remove_rows("m1", vec![closed.key.clone()]);
    deliver(&store, &mut mac);
    let frame = store.take_frame().expect("the value frame");
    assert_eq!(frame.values.len(), 1, "the row still listed redraws in place");
    screen.apply(&store, &frame);
    let key = frame.values[0].key;
    assert!(store.value(key).is_some(), "a listed row keeps its value");
    // The delete animates on the next frame; after it, the value goes.
    store.prepare();
    let frame = store.take_frame().expect("the delete frame");
    assert_eq!(frame.structure.deleted_items.len(), 1, "{:?}", frame.structure);
    screen.apply(&store, &frame);
    store.prepare();
    assert!(store.value(key).is_none(), "a row no plan lists drops its value");
    screen.assert_fresh(&store);
    expect(&store, &[&mac], &mut OracleFolds::new());
    // It comes back (a reset that lists it again): a new row, drawn fresh.
    let mut rows: Vec<_> = mac.live.iter().map(|ws| ws.input()).collect();
    rows.push(closed.input());
    store.reset_rows("m1", rows);
    store.prepare();
    let frame = store.take_frame().expect("the insert frame");
    assert_eq!(frame.structure.inserted_items.len(), 1, "{:?}", frame.structure);
    screen.apply(&store, &frame);
    screen.assert_fresh(&store);
}

#[test]
fn needs_you_pulls_a_row_up_and_back_to_its_slot() {
    let mut mac = FakeMac::new("m1", "S1", 4, 1, 2, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    let before = shown(&store);
    let ws = mac.ws_mut(4).unwrap();
    ws.needs_you = true;
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    let frame = store.take_frame().unwrap();
    // A new Needs You section with its title, and the row moving into it.
    assert_eq!(frame.structure.inserted_sections, vec![0]);
    screen.apply(&store, &frame);
    screen.assert_fresh(&store);
    expect(&store, &[&mac], &mut OracleFolds::new());
    assert_eq!(&shown(&store)[..3], ["[needs]", "title needs", "m1-k5"]);
    // Its group counts the members still listed under it.
    assert!(shown(&store).contains(&"Group 0 (1)".to_owned()), "{:?}", shown(&store));
    let ws = mac.ws_mut(4).unwrap();
    ws.needs_you = false;
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    screen.sync(&store);
    assert_eq!(shown(&store), before, "back to its exact sidebar slot");
    screen.assert_fresh(&store);
}

#[test]
fn a_cached_mac_lists_in_order_but_never_claims_needs_you() {
    let mut mac = FakeMac::new("m1", "S1", 3, 0, 0, 0);
    mac.ws_mut(1).unwrap().needs_you = true;
    let store = live_store(&[&mac]);
    assert_eq!(shown(&store)[0], "[needs]");
    store.set_macs(vec![mac.info(MacState::Cached)]);
    store.prepare();
    assert_eq!(shown(&store), vec!["[workspaces]", "m1-k1", "m1-k2", "m1-k3"]);
    store.set_macs(vec![mac.info(MacState::Offline)]);
    store.prepare();
    assert!(shown(&store).is_empty());
}

#[test]
fn folds_are_the_phones_and_a_new_group_takes_the_macs_once() {
    let mut mac = FakeMac::new("m1", "S1", 1, 3, 2, 0);
    let store = live_store(&[&mac]);
    let groups = mac.groups();
    // Group 2 starts folded on the Mac (FakeMac folds every third group).
    assert!(shown(&store).contains(&"Group 2 (2, folded)".to_owned()), "{:?}", shown(&store));
    assert_eq!(store.fold("m1", &groups[2]), Some(true));
    // The phone opens it; the Mac folding it again does not fold the phone's.
    store.set_fold("m1", &groups[2], false);
    store.prepare();
    // The Mac opens and folds it again on its own sidebar: the phone's stays open.
    for collapsed in [false, true] {
        let patch = GroupPatch { collapsed: Some(collapsed), ..GroupPatch::default() };
        assert!(mac.apply(vec![Op::GroupUpdate { id: groups[2].clone(), patch }]));
    }
    deliver(&store, &mut mac);
    store.prepare();
    let rows = shown(&store);
    assert!(rows.contains(&"Group 2 (2)".to_owned()), "{rows:?}");
    // The phone folds Group 0: its header stays, its rows leave, animated.
    let mut screen = Screen::start(&store);
    store.set_fold("m1", &groups[0], true);
    store.prepare();
    let frame = store.take_frame().unwrap();
    assert_eq!(frame.structure.deleted_items.len(), 2);
    assert_eq!(frame.values.len(), 1, "the header redraws its chevron in place");
    screen.apply(&store, &frame);
    screen.assert_fresh(&store);
}

#[test]
fn an_empty_group_keeps_its_place() {
    let mut mac = FakeMac::new("m1", "S1", 2, 2, 1, 0);
    let store = live_store(&[&mac]);
    // The Mac's only member of Group 0 moves to the top level, after the loose rows.
    let item = mac.item_of(&mac.live[2].clone());
    let to = cmux_layout_reducer::sidebar_doc::Target::end(&machine_section_id("S1"));
    assert!(mac.apply(vec![Op::Move { items: vec![item], to }]));
    deliver(&store, &mut mac);
    store.prepare();
    assert_eq!(
        &shown(&store)[1..],
        ["m1-k1", "m1-k2", "Group 0 (0)", "Group 1 (1)", "  m1-k4", "m1-k3"]
    );
    expect(&store, &[&mac], &mut OracleFolds::new());
}

#[test]
fn a_new_workspace_shows_before_the_mac_places_it_and_stays_put_after() {
    let mut mac = FakeMac::new("m1", "S1", 2, 1, 1, 0);
    let store = live_store(&[&mac]);
    let ws = mac.open();
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    expect(&store, &[&mac], &mut OracleFolds::new());
    let before = shown(&store);
    // The daemon adopts it at the end of the machine section: no move.
    assert!(mac.apply(vec![Op::Adopt {
        refs: vec![reference("S1", ws.resource.as_deref().unwrap())],
        to: None
    }]));
    deliver(&store, &mut mac);
    store.prepare();
    expect(&store, &[&mac], &mut OracleFolds::new());
    assert_eq!(shown(&store), before);
}

#[test]
fn two_macs_list_one_after_the_other_and_pins_interleave_by_place() {
    let a = FakeMac::new("ma", "SA", 2, 0, 0, 2);
    let b = FakeMac::new("mb", "SB", 2, 0, 0, 1);
    let store = live_store(&[&a, &b]);
    assert_eq!(
        shown(&store),
        vec![
            "[pinned]",
            "title pinned",
            "ma-k1",
            "mb-k1",
            "ma-k2",
            "[workspaces]",
            "title workspaces",
            "mb-k2",
        ]
    );
    expect(&store, &[&a, &b], &mut OracleFolds::new());
    // Scoped to one Mac: only its rows.
    store.set_view(ViewOptions { scope: Some("mb".into()), other_sections_shown: false });
    store.prepare();
    assert_eq!(
        shown(&store),
        vec!["[pinned]", "title pinned", "mb-k1", "[workspaces]", "title workspaces", "mb-k2"]
    );
}

#[test]
fn a_burst_between_frames_is_one_frame_to_the_latest_state() {
    let mut mac = FakeMac::new("m1", "S1", 6, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    // 50 changes land between two display frames: moves, a row that opens
    // and closes again, titles.
    let opened = mac.open();
    store.upsert_rows("m1", vec![opened.input()]);
    store.prepare();
    for n in 0..50 {
        let at = n % mac.live.len();
        let item = mac.item_of(&mac.live[at].clone());
        let to = mac.top_target(n * 7);
        mac.apply(vec![Op::Move { items: vec![item], to }]);
        let ws = mac.ws_mut(n * 3).unwrap();
        ws.title = format!("t{n}");
        ws.rev += 1;
        store.upsert_rows("m1", vec![ws.clone().input()]);
        deliver(&store, &mut mac);
        store.prepare();
    }
    let gone = mac.live.iter().position(|ws| ws.key == opened.key).unwrap();
    mac.close(gone);
    store.remove_rows("m1", vec![opened.key]);
    deliver(&store, &mut mac);
    store.prepare();
    let frame = store.take_frame().expect("one frame");
    assert!(store.take_frame().is_none(), "the burst is one frame");
    // The row that came and went between frames never shows.
    assert!(frame.target.plan.index().len() == screen.plan.index().len());
    assert!(frame.structure.inserted_items.is_empty() && frame.structure.deleted_items.is_empty());
    screen.apply(&store, &frame);
    screen.assert_fresh(&store);
    expect(&store, &[&mac], &mut OracleFolds::new());
}

#[test]
fn a_change_mid_animation_retargets_from_where_rows_are_going() {
    let mut mac = FakeMac::new("m1", "S1", 5, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    // Frame 1 starts row 5 sliding to the top.
    let item = mac.item_of(&mac.live[4].clone());
    let to = mac.top_target(0);
    mac.apply(vec![Op::Move { items: vec![item.clone()], to }]);
    deliver(&store, &mut mac);
    store.prepare();
    let first = store.take_frame().unwrap();
    screen.apply(&store, &first);
    // Before it settles the Mac moves it again, to the end.
    let to = cmux_layout_reducer::sidebar_doc::Target::end(&machine_section_id("S1"));
    mac.apply(vec![Op::Move { items: vec![item], to }]);
    deliver(&store, &mut mac);
    store.prepare();
    let second = store.take_frame().unwrap();
    // Worked out from the first frame's target, not from the old order: one move, from the top.
    assert_eq!(second.base, first.target.plan.version);
    assert_eq!(second.structure.moved_items.len(), 1);
    assert_eq!(second.structure.moved_items[0].0.item, 0, "from where the row is going (the top)");
    screen.apply(&store, &second);
    assert_eq!(&shown(&store)[1..], ["m1-k1", "m1-k2", "m1-k3", "m1-k4", "m1-k5"]);
}

#[test]
fn a_gap_in_the_stream_refetches_and_a_repeat_is_ignored() {
    let mut mac = FakeMac::new("m1", "S1", 4, 0, 0, 0);
    let store = live_store(&[&mac]);
    let item = mac.item_of(&mac.live[3].clone());
    let to = mac.top_target(0);
    mac.apply(vec![Op::Move { items: vec![item.clone()], to }]);
    let lost = mac.outbox.pop().unwrap();
    let to = mac.top_target(2);
    mac.apply(vec![Op::Move { items: vec![item], to }]);
    let next = mac.outbox.pop().unwrap();
    let reply = store.apply_doc_batch("m1", &serde_json::to_vec(&next).unwrap());
    assert!(reply.refetch, "a batch after a lost one asks for the document");
    assert!(store.load_doc("m1", &mac.sidebar_get()).ok);
    let reply = store.apply_doc_batch("m1", &serde_json::to_vec(&lost).unwrap());
    assert!(reply.ok && !reply.refetch, "an old batch is stale: {reply:?}");
    store.prepare();
    expect(&store, &[&mac], &mut OracleFolds::new());
}

#[test]
fn the_disk_reopens_to_the_last_list_cached_and_without_needs_you() {
    let dir = tempfile::tempdir().unwrap();
    let mut mac = FakeMac::new("m1", "S1", 3, 1, 2, 1);
    mac.ws_mut(2).unwrap().needs_you = true;
    let live_rows;
    {
        let store = WorkspacesList::open(dir.path()).unwrap();
        store.set_macs(vec![mac.info(MacState::Live)]);
        store.load_doc("m1", &mac.sidebar_get());
        send_rows(&store, &mac);
        store.prepare();
        let ws = mac.ws_mut(0).unwrap();
        ws.title = "latest".into();
        ws.rev += 1;
        store.upsert_rows("m1", vec![ws.input()]);
        store.set_fold("m1", &mac.groups()[0], true);
        store.prepare();
        live_rows = shown(&store);
        store.flush();
    }
    let store = WorkspacesList::open(dir.path()).unwrap();
    let mut folds = OracleFolds::new();
    folds.insert(("m1".into(), mac.groups()[0].clone()), true);
    // First paint: the same order and folds, Needs You held back until the Mac is live again.
    assert_eq!(shown(&store), oracle(&[(&mac, MacState::Cached)], &mut folds));
    assert_ne!(shown(&store), live_rows);
    let key =
        store.shown().plan.sections[0].rows.iter().find(|r| r.id.contains("m1-k1")).unwrap().key;
    assert_eq!(&*store.value(key).unwrap().title, "latest", "the newest value, not an older one");
    store.set_macs(vec![mac.info(MacState::Live)]);
    store.prepare();
    assert_eq!(shown(&store), live_rows);
}

#[test]
fn sign_out_empties_the_store_and_its_disk() {
    let dir = tempfile::tempdir().unwrap();
    let mac = FakeMac::new("m1", "S1", 3, 0, 0, 0);
    {
        let store = WorkspacesList::open(dir.path()).unwrap();
        store.set_macs(vec![mac.info(MacState::Live)]);
        send_rows(&store, &mac);
        store.prepare();
        store.clear();
        assert!(shown(&store).is_empty());
    }
    let store = WorkspacesList::open(dir.path()).unwrap();
    assert!(store.shown().plan.sections.is_empty());
}

#[test]
fn a_mac_without_a_document_lists_its_live_order() {
    let mac = FakeMac::new("m1", "S1", 3, 0, 0, 0);
    let store = WorkspacesList::in_memory();
    store.set_macs(vec![mac.info(MacState::Live)]);
    send_rows(&store, &mac);
    store.prepare();
    assert_eq!(shown(&store), vec!["[workspaces]", "m1-k1", "m1-k2", "m1-k3"]);
}

#[test]
fn a_group_sorted_by_name_lists_its_members_by_name() {
    let mut mac = FakeMac::new("m1", "S1", 0, 1, 3, 0);
    let group = mac.groups()[0].clone();
    let patch = GroupPatch {
        sort: cmux_layout_reducer::sidebar_doc::Patch::Set("name".into()),
        ..GroupPatch::default()
    };
    assert!(mac.apply(vec![Op::GroupUpdate { id: group, patch }]));
    for (ws, title) in mac.live.iter_mut().zip(["b 10", "B 9", "a"]) {
        ws.title = title.into();
    }
    let store = live_store(&[&mac]);
    assert_eq!(&shown(&store)[1..], ["Group 0 (3)", "  m1-k3", "  m1-k2", "  m1-k1"]);
    // A rename that changes its place moves it.
    let mut screen = Screen::start(&store);
    let ws = mac.ws_mut(2).unwrap();
    ws.title = "z".into();
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    let frame = store.take_frame().unwrap();
    assert_eq!(frame.structure.moved_items.len(), 1);
    screen.apply(&store, &frame);
    assert_eq!(&shown(&store)[1..], ["Group 0 (3)", "  m1-k2", "  m1-k1", "  m1-k3"]);
    screen.assert_fresh(&store);
    let _ = RowKind::Title { section: cmux_mobile_workspaces_list::plan::SectionKind::NeedsYou };
}

#[test]
fn a_row_that_closes_and_comes_back_between_frames_redraws_its_new_value() {
    // Review finding: the row never left the list on screen, so no insert
    // drew it fresh, and the value lane did not name it: the cell kept its
    // old value.
    let mut mac = FakeMac::new("m1", "S1", 4, 0, 0, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    // Closed and back with a new value, no plan between.
    let key = mac.live[1].key.clone();
    store.remove_rows("m1", vec![key]);
    let ws = mac.ws_mut(1).unwrap();
    ws.title = "back".into();
    ws.shape = 2;
    ws.rev += 1;
    store.upsert_rows("m1", vec![ws.input()]);
    store.prepare();
    screen.sync(&store);
    screen.assert_fresh(&store);
    // Left out of a reset, planned (no frame taken), then listed again.
    let key = mac.live[2].key.clone();
    let rest: Vec<_> = mac.live.iter().filter(|ws| ws.key != key).map(|ws| ws.input()).collect();
    store.reset_rows("m1", rest);
    store.prepare();
    let ws = mac.ws_mut(2).unwrap();
    ws.title = "again".into();
    ws.rev += 1;
    send_rows(&store, &mac);
    store.prepare();
    screen.sync(&store);
    screen.assert_fresh(&store);
    expect(&store, &[&mac], &mut OracleFolds::new());
}

#[test]
fn sign_out_empties_the_list_on_the_next_frame_and_keeps_keys_stable() {
    // Review finding: clear() changed what the list shows with no frame,
    // dropped the values of rows still on screen, and reused keys.
    let mac = FakeMac::new("m1", "S1", 3, 1, 2, 0);
    let store = live_store(&[&mac]);
    let mut screen = Screen::start(&store);
    let before = store.shown();
    let ids: std::collections::HashMap<_, _> = before
        .plan
        .sections
        .iter()
        .flat_map(|section| section.rows.iter().map(|row| (row.key, row.id.clone())))
        .collect();
    store.clear();
    // Until the main thread takes the frame, every row on screen keeps its value.
    screen.assert_fresh(&store);
    let frame = store.take_frame().expect("sign-out is a frame");
    assert_eq!(frame.base, before.plan.version, "worked out from what the list shows");
    assert_eq!(frame.structure.deleted_sections.len(), before.plan.sections.len());
    screen.apply(&store, &frame);
    assert!(screen.plan.sections.is_empty());
    store.prepare();
    assert!(ids.keys().all(|key| store.value(*key).is_none()), "nothing outlives sign-out");
    // Signed in again: the same rows take the same keys; no key names another row.
    store.set_macs(vec![mac.info(MacState::Live)]);
    assert!(store.load_doc("m1", &mac.sidebar_get()).ok);
    send_rows(&store, &mac);
    store.prepare();
    screen.sync(&store);
    screen.assert_fresh(&store);
    for section in &screen.plan.sections {
        for row in &section.rows {
            if let Some(id) = ids.get(&row.key) {
                assert_eq!(id, &row.id, "a key never names another row");
            }
        }
    }
    expect(&store, &[&mac], &mut OracleFolds::new());
}
