//! The binding as Swift uses it: a document from the daemon's own types, rows,
//! frames applied the way the contract says, values read by key.

use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Item, Section, WorkspaceRef, machine_section_id, order_key,
};

use super::*;

const SESSION: &str = "S1";

fn doc(resources: &[&str], group: &[&str]) -> Vec<u8> {
    let machine = machine_section_id(SESSION);
    let mut sections = vec![Section::machine(SESSION), Section::pinned()];
    for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
        section.order = key;
    }
    let mut items = Vec::new();
    let mut top = order_key::spread(resources.len() + 1).into_iter();
    for resource in resources {
        let mut item = Item::workspace(WorkspaceRef::new(SESSION, resource), &machine);
        item.order = top.next().unwrap();
        items.push(item);
    }
    let body = Body::Group { name: "Group".into(), color: None, icon: None, collapsed: false, profile: None };
    let mut header = Item::new("itm_g_1", &machine, body);
    header.order = top.next().unwrap();
    items.push(header);
    for (resource, key) in group.iter().zip(order_key::spread(group.len())) {
        let mut item = Item::workspace(WorkspaceRef::new(SESSION, resource), &machine);
        item.parent = Some("itm_g_1".into());
        item.order = key;
        items.push(item);
    }
    serde_json::to_vec(&serde_json::json!({ "result": Doc::from_parts(1, sections, items) })).unwrap()
}

fn row(id: &str, resource: &str, rev: u8) -> ListRowInput {
    ListRowInput {
        id: id.into(),
        resource: Some(resource.into()),
        needs_you: false,
        title: id.into(),
        last_activity: None,
        shape: 0,
        payload: vec![rev],
    }
}

/// What Swift's data source holds: section keys and their row keys.
fn model(sections: &[ListSection]) -> Vec<(u64, Vec<u64>)> {
    sections.iter().map(|s| (s.key, s.rows.clone())).collect()
}

/// `performBatchUpdates` with `structure` over `old`, by UIKit's rules.
fn perform(
    old: &[(u64, Vec<u64>)],
    structure: &ListStructure,
    new: &[(u64, Vec<u64>)],
) -> Vec<(u64, Vec<u64>)> {
    let old_section = |i: u32| old[i as usize].0;
    // Rows that stay: everything not deleted, moved, or in a deleted or moved-from section.
    let deleted: Vec<(u32, u32)> = structure.deleted_items.iter().map(|p| (p.section, p.item)).collect();
    let moved_from: Vec<(u32, u32)> =
        structure.moved_items.iter().map(|m| (m.from.section, m.from.item)).collect();
    let mut out: Vec<(u64, Vec<Option<u64>>)> =
        new.iter().map(|(key, rows)| (*key, vec![None; rows.len()])).collect();
    let new_index = |key: u64| new.iter().position(|(k, _)| *k == key);
    for (s, (key, rows)) in old.iter().enumerate() {
        let s = s as u32;
        if structure.deleted_sections.contains(&s) {
            continue;
        }
        let to = new_index(*key).expect("a kept section is in the new model");
        let mut stay = rows
            .iter()
            .enumerate()
            .filter(|(i, _)| !deleted.contains(&(s, *i as u32)) && !moved_from.contains(&(s, *i as u32)))
            .map(|(_, row)| *row);
        let inserted: Vec<u32> = structure
            .inserted_items
            .iter()
            .chain(structure.moved_items.iter().map(|m| &m.to))
            .filter(|p| p.section as usize == to)
            .map(|p| p.item)
            .collect();
        for (i, slot) in out[to].1.iter_mut().enumerate() {
            if !inserted.contains(&(i as u32)) {
                *slot = stay.next();
            }
        }
        assert!(stay.next().is_none(), "section {} keeps more rows than it has slots", old_section(s));
    }
    for m in &structure.moved_items {
        out[m.to.section as usize].1[m.to.item as usize] =
            Some(old[m.from.section as usize].1[m.from.item as usize]);
    }
    for p in &structure.inserted_items {
        out[p.section as usize].1[p.item as usize] = Some(new[p.section as usize].1[p.item as usize]);
    }
    for s in &structure.inserted_sections {
        out[*s as usize].1 = new[*s as usize].1.iter().copied().map(Some).collect();
    }
    out.into_iter()
        .map(|(key, rows)| (key, rows.into_iter().map(|r| r.expect("every slot filled")).collect()))
        .collect()
}

fn texts(store: &WorkspacesListStore) -> Vec<String> {
    let mut out = Vec::new();
    for (s, _) in store.current().sections.iter().enumerate() {
        for row in store.rows(s as u32) {
            out.push(match row.kind {
                ListRowKind::Title { section } => format!("title {section:?}"),
                ListRowKind::Workspace { workspace, .. } => {
                    format!("{}{workspace}", "  ".repeat(row.depth.into()))
                }
                ListRowKind::GroupHeader { name, folded, members, .. } => {
                    format!("{name} ({members}{})", if folded { ", folded" } else { "" })
                }
            });
        }
    }
    out
}

fn live(store: &WorkspacesListStore) {
    store.set_macs(vec![ListMac { mac: "m1".into(), session: SESSION.into(), state: ListMacState::Live }]);
}

#[test]
fn a_document_and_rows_list_in_the_macs_order() {
    let store = WorkspacesListStore::in_memory();
    live(&store);
    assert!(store.load_doc("m1".into(), doc(&["r2", "r1"], &["r3"])).ok);
    store.reset_rows("m1".into(), vec![row("a", "r1", 0), row("b", "r2", 0), row("c", "r3", 0)]);
    assert!(store.prepare());
    let frame = store.take_frame().expect("the first frame");
    assert_eq!(frame.base, 0);
    assert!(store.take_frame().is_none());
    assert_eq!(texts(&store), ["b", "a", "Group (1)", "  c"]);
    let rows = store.rows(0);
    let ListRowKind::Workspace { mac, workspace } = &rows[0].kind else { panic!("{rows:?}") };
    assert_eq!((mac.as_str(), workspace.as_str()), ("m1", "b"));
    assert_eq!(store.row(rows[0].key), Some(rows[0].clone()));
    assert_eq!(store.value(rows[0].key).unwrap().payload, vec![0]);
    assert!(store.value(rows[2].key).is_none(), "a header has no value");
}

#[test]
fn frames_apply_as_swift_applies_them() {
    let store = WorkspacesListStore::in_memory();
    live(&store);
    store.load_doc("m1".into(), doc(&["r1", "r2", "r3"], &["r4", "r5"]));
    let rows: Vec<ListRowInput> = (1..=5).map(|n| row(&format!("k{n}"), &format!("r{n}"), 0)).collect();
    store.reset_rows("m1".into(), rows.clone());
    store.prepare();
    let mut shown = model(&store.take_frame().unwrap().sections);
    // A reorder, a row into Needs You, a value change and a closed row in one burst.
    store.load_doc("m1".into(), doc(&["r3", "r1"], &["r4", "r5"]));
    let mut needs = rows[0].clone();
    needs.needs_you = true;
    needs.payload = vec![1];
    let mut renamed = rows[4].clone();
    renamed.payload = vec![2];
    renamed.shape = 1;
    store.upsert_rows("m1".into(), vec![needs, renamed]);
    store.remove_rows("m1".into(), vec!["k2".into()]);
    assert!(store.prepare());
    let frame = store.take_frame().expect("one frame for the burst");
    assert!(store.take_frame().is_none(), "one frame per burst");
    let target = model(&frame.sections);
    assert_eq!(perform(&shown, &frame.structure, &target), target, "{:?}", frame.structure);
    shown = target;
    assert_eq!(
        texts(&store),
        ["title NeedsYou", "k1", "title Workspaces", "k3", "Group (2)", "  k4", "  k5"]
    );
    // k1 went to the Needs You section the batch inserts: it gets a fresh
    // cell, so the value lane leaves it out. k5 stayed and took a new shape:
    // the value lane redraws it in place, at its new path.
    assert_eq!(frame.structure.inserted_sections, vec![0]);
    let k5 = frame.values.iter().map(|change| {
        assert_eq!(shown[change.at.section as usize].1[change.at.item as usize], change.key);
        (store.value(change.key).unwrap().payload, change.height_changed)
    });
    assert_eq!(k5.collect::<Vec<_>>(), [(vec![2], true)], "{:?}", frame.values);
}

#[test]
fn a_fold_is_the_phones_and_moves_nothing_else() {
    let store = WorkspacesListStore::in_memory();
    live(&store);
    store.load_doc("m1".into(), doc(&["r1"], &["r2", "r3"]));
    store.reset_rows("m1".into(), vec![row("a", "r1", 0), row("b", "r2", 0), row("c", "r3", 0)]);
    store.prepare();
    let shown = model(&store.take_frame().unwrap().sections);
    assert_eq!(store.fold("m1".into(), "itm_g_1".into()), Some(false), "learned from the Mac");
    store.set_fold("m1".into(), "itm_g_1".into(), true);
    store.prepare();
    let frame = store.take_frame().unwrap();
    assert_eq!(frame.structure.deleted_items.len(), 2);
    assert_eq!(frame.values.len(), 1, "the header redraws folded");
    assert_eq!(perform(&shown, &frame.structure, &model(&frame.sections)), model(&frame.sections));
    assert_eq!(texts(&store), ["a", "Group (2, folded)"]);
}

#[test]
fn a_bad_document_keeps_the_list_and_says_why() {
    let store = WorkspacesListStore::in_memory();
    live(&store);
    store.load_doc("m1".into(), doc(&["r1"], &[]));
    store.reset_rows("m1".into(), vec![row("a", "r1", 0)]);
    store.prepare();
    store.take_frame();
    let reply = store.load_doc("m1".into(), b"{not json".to_vec());
    assert!(!reply.ok && reply.error.is_some(), "{reply:?}");
    assert!(!store.prepare());
    assert_eq!(texts(&store), ["a", "Group (0)"]);
}

#[test]
fn the_disk_paints_the_last_list_cached() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_string_lossy().into_owned();
    {
        let store = WorkspacesListStore::open(path.clone()).unwrap();
        assert!(store.persistent());
        live(&store);
        store.load_doc("m1".into(), doc(&["r1", "r2"], &[]));
        let mut needs = row("b", "r2", 0);
        needs.needs_you = true;
        store.reset_rows("m1".into(), vec![row("a", "r1", 0), needs]);
        store.prepare();
        store.take_frame();
        assert_eq!(texts(&store)[..2], ["title NeedsYou", "b"]);
        store.flush();
    }
    let store = WorkspacesListStore::open(path).unwrap();
    let first = store.current();
    assert!(first.structure == ListStructure::default() && first.values.is_empty());
    assert_eq!(texts(&store), ["a", "b", "Group (0)"], "cached: nothing claims Needs You");
    store.clear();
    // Sign-out is a frame: the list empties when the main thread takes it.
    let frame = store.take_frame().expect("sign-out is a frame");
    assert_eq!(frame.structure.deleted_sections.len(), 1);
    assert!(frame.sections.is_empty() && store.current().sections.is_empty());
}
