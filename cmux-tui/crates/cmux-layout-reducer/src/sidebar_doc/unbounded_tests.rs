//! The sidebar takes any number of sections and items (issue 74711: "why
//! does it say that my sidebar is full? there should be no limit to my
//! sidebar"). The document refused every change once it held more than 64
//! sections or 20,000 items; there was no buffer or wire format behind those
//! numbers. These tests run each kind of change well past both, and hold the
//! section lookups the document answers per item to its index (the linear
//! scans they replace made a full check cost sections x items).

use std::time::Instant;

use super::reduce::{apply_in_place, check, repair};
use super::view::{LiveWorkspace, ViewRequest, view};
use super::*;

const HOME: &str = "home-mac";

fn minter() -> impl FnMut() -> ItemId {
    let mut n = 0;
    move || {
        n += 1;
        format!("itm_minted_{n}")
    }
}

fn session(n: usize) -> String {
    format!("vm-{n:05}")
}

/// Pinned, home's machine section and `machines` other machine sections,
/// each holding `per_machine` loose workspaces, and `pinned` of home's
/// workspaces in Pinned.
fn big(machines: usize, per_machine: usize, pinned: usize) -> Doc {
    let mut sections = vec![Section::pinned(), Section::machine(HOME)];
    for n in 0..machines {
        sections.push(Section::machine(&session(n)));
    }
    sections[0].order = "1".into();
    let middle = order_key::spread(sections.len() - 1);
    for (section, key) in sections.iter_mut().skip(1).zip(middle) {
        section.order = key;
    }
    let mut items = Vec::new();
    let keys = order_key::spread(per_machine.max(pinned));
    for n in 0..machines {
        let session = session(n);
        for (w, key) in keys.iter().take(per_machine).enumerate() {
            let mut item = Item::workspace(
                WorkspaceRef::new(&session, &format!("w{w}")),
                &machine_section_id(&session),
            );
            item.order = key.clone();
            items.push(item);
        }
    }
    for (w, key) in keys.iter().take(pinned).enumerate() {
        let mut item =
            Item::workspace(WorkspaceRef::new(HOME, &format!("p{w}")), PINNED_SECTION_ID);
        item.order = key.clone();
        items.push(item);
    }
    Doc::from_parts(1, sections, items)
}

#[test]
fn a_sidebar_past_64_sections_and_20000_items_takes_every_change() {
    // 2,002 sections and 30,000 items: 31 times the old section cap, 1.5 times the item cap.
    let mut doc = big(2_000, 10, 10_000);
    assert_eq!(doc.sections().len(), 2_002);
    assert_eq!(doc.item_count(), 30_000);
    check(&doc).expect("a large document passes the invariants");

    // A new machine's workspace makes its section (the old cap refused exactly this).
    let adopt = Op::Adopt { refs: vec![WorkspaceRef::new("vm-new", "w0")], to: None };
    apply_in_place(&mut doc, &[adopt], &mut minter()).expect("adopt past the old cap");
    assert!(doc.machine_section("vm-new").is_some());
    assert_eq!(doc.sections().len(), 2_003);

    // A custom section, a move into it, a pin, an item add.
    let custom = Section::new("sec_custom_big", SectionKind::Custom, Region::Middle);
    let moved = workspace_item_id(&WorkspaceRef::new(HOME, "p0"));
    let add = NewItem {
        id: Some("itm_url_big".into()),
        body: serde_json::from_value(
            serde_json::json!({"type": "url", "url": "https://example.com"}),
        )
        .expect("url body"),
        shows_label: true,
        span: None,
        extra: Default::default(),
    };
    apply_in_place(
        &mut doc,
        &[
            Op::SectionAdd { section: custom, place: SectionPlace::default() },
            Op::Move { items: vec![moved.clone()], to: Target::end("sec_custom_big") },
            Op::ItemAdd { item: add, to: Target::end("sec_custom_big") },
            Op::Pin { items: vec![moved.clone()] },
        ],
        &mut minter(),
    )
    .expect("changes past the old cap");
    assert_eq!(doc.item(&moved).map(|i| i.section.as_str()), Some(PINNED_SECTION_ID));
    assert!(doc.item("itm_url_big").is_some());
    check(&doc).expect("still valid");
}

#[test]
fn repair_keeps_every_item_of_a_large_document() {
    // One bad row makes the document fail its check; the repair used to cut it to 20,000 items.
    let mut doc = big(100, 200, 5_000);
    let mut bad = Section::new("sec_bad_title", SectionKind::Custom, Region::Middle);
    bad.title = Some("x".repeat(500));
    bad.order = "z".into();
    let before = doc.item_count();
    assert_eq!(before, 25_000);
    let (mut sections, items) = doc.to_parts();
    sections.push(bad);
    doc = Doc::from_parts(doc.revision, sections, items);
    assert!(check(&doc).is_err());
    assert!(repair(&mut doc));
    check(&doc).expect("repaired");
    assert_eq!(doc.item_count(), before);
    assert_eq!(doc.sections().len(), 103);
}

#[test]
fn section_lookups_follow_every_section_change() {
    let mut doc = big(300, 1, 0);
    // Removing, re-adding and reordering sections keeps every lookup answering the row it names.
    let forget: Vec<Op> =
        (0..300).step_by(3).map(|n| Op::MachineForget { session_id: session(n) }).collect();
    apply_in_place(&mut doc, &forget, &mut minter()).expect("forget a third");
    let place = SectionPlace { index: Some(0), ..SectionPlace::default() };
    apply_in_place(
        &mut doc,
        &[Op::SectionMove { id: machine_section_id(&session(299)), place }],
        &mut minter(),
    )
    .expect("move");
    for (at, section) in doc.sections().iter().enumerate() {
        assert_eq!(doc.section(&section.id).map(|s| &s.id), Some(&section.id), "at {at}");
        if let Some(machine) = section.kind.machine() {
            assert_eq!(doc.machine_section(machine).map(|s| &s.id), Some(&section.id));
        }
    }
    for n in (0..300).step_by(3) {
        assert!(doc.machine_section(&session(n)).is_none());
        assert!(doc.section(&machine_section_id(&session(n))).is_none());
    }
    assert_eq!(doc.sections().len(), 2 + 200);
    check(&doc).expect("valid");
}

/// Austin's sidebar (issue 74711): 64 sections, 55 of them machines that no
/// longer exist. A new Cloud machine's workspace is placed, and forgetting the
/// gone machines in one change empties them out.
#[test]
fn the_sidebar_that_hit_the_cap_takes_a_new_machine_and_sheds_the_gone_ones() {
    let mut doc = big(62, 3, 116);
    assert_eq!(doc.sections().len(), 64);
    let adopt = Op::Adopt { refs: vec![WorkspaceRef::new("vm-next", "w0")], to: None };
    apply_in_place(&mut doc, &[adopt], &mut minter()).expect("the 65th section");
    let forget: Vec<Op> = (0..55).map(|n| Op::MachineForget { session_id: session(n) }).collect();
    apply_in_place(&mut doc, &forget, &mut minter()).expect("forget the gone machines");
    assert_eq!(doc.sections().len(), 65 - 55);
    assert_eq!(doc.item_count(), 3 * 7 + 116 + 1);
    check(&doc).expect("valid");
}

/// A full check of a large document costs about its rows, not sections x
/// items: with the section index it reads each item's section once. The bound
/// is generous (debug build, shared runner); the linear lookups it replaces
/// did about 30 million section comparisons here.
#[test]
fn a_full_check_and_a_view_of_a_large_document_stay_fast() {
    let doc = big(3_000, 10, 0);
    let start = Instant::now();
    check(&doc).expect("valid");
    let live: Vec<LiveWorkspace> = (0..3_000)
        .map(|n| LiveWorkspace { session_id: session(n), workspace_id: "w0".into(), title: None })
        .collect();
    let rows = view(&doc, &ViewRequest { live, collapsed: Some(vec![]), ..Default::default() });
    assert!(rows.len() >= 3_000);
    let elapsed = start.elapsed();
    assert!(elapsed.as_secs() < 20, "check and view of 30,000 items took {elapsed:?}");
}
