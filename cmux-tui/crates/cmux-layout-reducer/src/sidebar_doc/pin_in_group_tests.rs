//! Pin on a workspace that is a member of a group pins it inside that group
//! (plans/cmux-next/pinning-DESIGN.md rules 3 and 4): it stays a member, carries
//! the mark (`extra.pinned`) and lists with the group's other pinned members,
//! first, in pin order. One test per consequence; each assertion says what the
//! person sees.

use serde_json::Value;

use super::doc::Doc;
use super::model::*;
use super::reduce::{apply_in_place, apply_rows, check};

const SESSION: &str = "s1";

fn reference(id: &str) -> WorkspaceRef {
    WorkspaceRef::new(SESSION, id)
}

fn ws(id: &str) -> ItemId {
    workspace_item_id(&reference(id))
}

fn machine() -> SectionId {
    machine_section_id(SESSION)
}

fn run(doc: &mut Doc, ops: Vec<Op>) -> Vec<Op> {
    let mut next = 0;
    let mut mint = || {
        next += 1;
        format!("minted{next}")
    };
    let inverse = apply_in_place(doc, &ops, &mut mint).expect("the reducer takes the ops").inverse;
    check(doc).expect("the document passes the invariants");
    inverse
}

fn group(id: &str, items: &[&str], to: Option<Target>) -> Op {
    Op::GroupCreate {
        id: Some(id.into()),
        name: id.into(),
        color: None,
        icon: None,
        profile: None,
        items: items.iter().map(|w| ws(w)).collect(),
        to,
    }
}

/// Machine section: w0, group g1 (w1, w2, w3), group g2 (w4, w5), w9.
fn fixture() -> Doc {
    let mut section = Section::machine(SESSION);
    section.order = super::order_key::spread(1).remove(0);
    let mut doc = Doc::from_parts(0, vec![section], vec![]);
    let refs = ["w0", "w1", "w2", "w3", "w4", "w5", "w9"].map(reference).to_vec();
    run(&mut doc, vec![Op::Adopt { refs, to: None }]);
    run(&mut doc, vec![group("g1", &["w1", "w2", "w3"], None), group("g2", &["w4", "w5"], None)]);
    doc
}

/// One sibling list in order, workspace ids unwrapped.
fn list(doc: &Doc, section: &str, parent: Option<&str>) -> Vec<String> {
    doc.list(section, parent)
        .map(|item| {
            item.body.workspace().map_or_else(|| item.id.clone(), |r| r.workspace_id.clone())
        })
        .collect()
}

fn pinned(doc: &Doc, id: &str) -> bool {
    doc.item(&ws(id)).expect("item").pinned_in_group()
}

/// No pin mark at all, also not a stale one a later move into a group would revive.
fn unmarked(doc: &Doc, id: &str) -> bool {
    !doc.item(&ws(id)).expect("item").extra.contains_key(PINNED_IN_GROUP_KEY)
}

fn pin(doc: &mut Doc, ids: &[&str]) -> Vec<Op> {
    run(doc, vec![Op::Pin { items: ids.iter().map(|id| ws(id)).collect() }])
}

fn unpin(doc: &mut Doc, ids: &[&str]) -> Vec<Op> {
    run(doc, vec![Op::Unpin { items: ids.iter().map(|id| ws(id)).collect() }])
}

fn into(group: &str, section: &str) -> Target {
    Target { section: section.into(), parent: Some(group.into()), ..Target::default() }
}

#[test]
fn fixture_lists_two_groups_between_loose_rows() {
    let doc = fixture();
    assert_eq!(list(&doc, &machine(), None), ["w0", "g1", "g2", "w9"]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2", "w3"]);
    assert_eq!(list(&doc, &machine(), Some("g2")), ["w4", "w5"]);
}

#[test]
fn pin_on_a_member_keeps_it_in_its_group_pinned_and_first() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    let item = doc.item(&ws("w3")).unwrap();
    assert_eq!(
        (item.section.clone(), item.parent.as_deref()),
        (machine(), Some("g1")),
        "it is still a member of its group"
    );
    assert!(item.pinned_in_group(), "it carries the pin its row draws");
    assert!(
        item.extra.get(UNPIN_TO_KEY).is_none(),
        "it went nowhere Unpin must bring it back from"
    );
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w1", "w2"], "at the top of its group");
    assert!(list(&doc, PINNED_SECTION_ID, None).is_empty(), "nothing joined the Pinned band");
    assert_eq!(list(&doc, &machine(), None), ["w0", "g1", "g2", "w9"], "nothing else moves");
}

#[test]
fn pins_in_a_group_keep_the_order_they_were_made_in() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    assert_eq!(
        list(&doc, &machine(), Some("g1")),
        ["w3", "w2", "w1"],
        "a pin goes last among pins"
    );
    assert!(pinned(&doc, "w3") && pinned(&doc, "w2") && !pinned(&doc, "w1"));
}

#[test]
fn pin_on_a_selection_pins_each_member_in_its_own_group_in_the_order_given() {
    let mut doc = fixture();
    // Two members of g1 (named last first), one of g2 and a loose row.
    pin(&mut doc, &["w3", "w1", "w5", "w9"]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w1", "w2"]);
    assert_eq!(list(&doc, &machine(), Some("g2")), ["w5", "w4"]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["w9"], "a loose row pins to the band");
    assert!(pinned(&doc, "w3") && pinned(&doc, "w1") && pinned(&doc, "w5"));
    assert!(!pinned(&doc, "w9"), "a band row is pinned by its place, not by the mark");
}

#[test]
fn pin_on_a_pinned_member_changes_nothing() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    let before = doc.to_parts();
    let inverse = pin(&mut doc, &["w3"]);
    assert_eq!(doc.to_parts(), before, "pinning a pin keeps its place");
    assert!(inverse.is_empty(), "and leaves nothing to undo");
}

#[test]
fn unpin_puts_a_pinned_member_first_among_the_groups_unpinned_members() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    unpin(&mut doc, &["w3"]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w2", "w3", "w1"]);
    assert!(unmarked(&doc, "w3"));
    assert_eq!(doc.item(&ws("w3")).unwrap().parent.as_deref(), Some("g1"), "it stays a member");
    assert!(pinned(&doc, "w2"), "the other pin stays");
}

#[test]
fn pin_on_a_member_of_a_pinned_group_pins_it_inside_that_group() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec!["g1".into()] }]);
    pin(&mut doc, &["w2"]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["g1"], "the band holds the group alone");
    assert_eq!(list(&doc, PINNED_SECTION_ID, Some("g1")), ["w2", "w1", "w3"]);
    assert!(pinned(&doc, "w2"));
    assert!(!pinned(&doc, "w1"), "a member of a pinned group is not pinned by that");
    unpin(&mut doc, &["w2"]);
    assert_eq!(
        list(&doc, PINNED_SECTION_ID, Some("g1")),
        ["w2", "w1", "w3"],
        "it stays in the group"
    );
    assert!(unmarked(&doc, "w2"));
}

#[test]
fn pin_group_and_unpin_group_take_the_members_pins_along() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::Pin { items: vec!["g1".into()] }]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, Some("g1")), ["w3", "w1", "w2"]);
    assert!(pinned(&doc, "w3"), "Pin Group keeps a member's pin");
    run(&mut doc, vec![Op::Unpin { items: vec!["g1".into()] }]);
    assert_eq!(list(&doc, &machine(), None), ["w0", "g1", "g2", "w9"]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w1", "w2"]);
    assert!(pinned(&doc, "w3"), "Unpin Group unpins the group, not its members");
}

#[test]
fn a_workspace_in_a_nested_group_pins_inside_that_group() {
    let mut doc = fixture();
    // g1: w1, inner (w2, w3).
    run(&mut doc, vec![group("inner", &["w2", "w3"], Some(into("g1", &machine())))]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "inner"]);
    pin(&mut doc, &["w3"]);
    assert_eq!(list(&doc, &machine(), Some("inner")), ["w3", "w2"]);
    assert!(pinned(&doc, "w3"));
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "inner"], "the outer group is as it was");
}

#[test]
fn an_unpinned_member_cannot_rest_among_the_pinned_ones() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    let first = Target { index: Some(0), ..into("g1", &machine()) };
    run(&mut doc, vec![Op::Move { items: vec![ws("w1")], to: first.clone() }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w2", "w1"]);
    // A row that joins the group lands under its pins too.
    run(&mut doc, vec![Op::Move { items: vec![ws("w0")], to: first }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w2", "w0", "w1"]);
    assert!(unmarked(&doc, "w0"), "a move does not pin");
}

#[test]
fn a_pinned_member_reorders_among_the_pinned_ones_only() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    // Asked to the end of the group: the end of its pins.
    run(&mut doc, vec![Op::Move { items: vec![ws("w3")], to: into("g1", &machine()) }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w2", "w3", "w1"]);
    assert!(pinned(&doc, "w3"), "a move does not unpin");
}

#[test]
fn a_pinned_member_moved_into_another_group_stays_pinned_there() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w5"]);
    run(&mut doc, vec![Op::Move { items: vec![ws("w3")], to: into("g2", &machine()) }]);
    assert_eq!(
        list(&doc, &machine(), Some("g2")),
        ["w5", "w3", "w4"],
        "last among that group's pins"
    );
    assert!(pinned(&doc, "w3"), "a move between groups does not unpin");
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2"]);
}

#[test]
fn a_pinned_member_moved_to_the_band_is_a_band_row() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec![ws("w0")] }]);
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::Move { items: vec![ws("w3")], to: Target::end(PINNED_SECTION_ID) }]);
    let item = doc.item(&ws("w3")).unwrap();
    assert_eq!((item.section.as_str(), item.parent.as_deref()), (PINNED_SECTION_ID, None));
    assert!(unmarked(&doc, "w3"), "its place says it is pinned now, not the mark");
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["w0", "w3"]);
}

#[test]
fn a_pinned_member_moved_to_the_list_is_a_plain_row() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::Move { items: vec![ws("w3")], to: Target::end(&machine()) }]);
    assert_eq!(list(&doc, &machine(), None), ["w0", "g1", "g2", "w9", "w3"]);
    assert!(unmarked(&doc, "w3"), "out of every group and out of the band: not pinned");
    // Back in a group it is an unpinned member: no stale mark revives.
    run(&mut doc, vec![Op::Move { items: vec![ws("w3")], to: into("g1", &machine()) }]);
    assert!(!pinned(&doc, "w3"));
}

#[test]
fn ungroup_keeps_a_pinned_member_pinned_in_the_band() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec![ws("w0")] }]);
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    let before = doc.to_parts();
    let ungroup = || vec![Op::GroupUngroup { id: "g1".into() }];
    let inverse = run(&mut doc, ungroup());
    assert_eq!(
        list(&doc, PINNED_SECTION_ID, None),
        ["w0", "w3", "w2"],
        "its pins join the Pinned band, last, in their order"
    );
    assert!(unmarked(&doc, "w3") && unmarked(&doc, "w2"), "a band row is pinned by its place");
    assert_eq!(
        list(&doc, &machine(), None),
        ["w1", "g2", "w9"],
        "the rest stay where the group was"
    );
    assert!(doc.item("g1").is_none());
    // Undo puts the group and its pins back.
    apply_rows(&mut doc, &inverse);
    assert_eq!(doc.to_parts(), before);
    // Unpin from the band is the band's rule: the top of its machine.
    run(&mut doc, ungroup());
    unpin(&mut doc, &["w3"]);
    assert_eq!(list(&doc, &machine(), None), ["w3", "w1", "g2", "w9"]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["w0", "w2"]);
}

#[test]
fn ungroup_of_a_pinned_group_leaves_every_member_a_band_row() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::Pin { items: vec![ws("w0"), "g1".into()] }]);
    run(&mut doc, vec![Op::GroupUngroup { id: "g1".into() }]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["w0", "w3", "w1", "w2"]);
    assert!(unmarked(&doc, "w3"));
}

#[test]
fn a_band_workspace_moved_into_a_group_is_a_pinned_member_there() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec![ws("w0"), ws("w9")] }]);
    pin(&mut doc, &["w3"]);
    // No index (the header drop, Move Workspace to Group): last of the group's pins.
    run(&mut doc, vec![Op::Move { items: vec![ws("w0")], to: into("g1", &machine()) }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w0", "w1", "w2"]);
    assert!(pinned(&doc, "w0"), "a pin from the band is a pin in the group");
    assert!(
        doc.item(&ws("w0")).unwrap().extra.get(UNPIN_TO_KEY).is_none(),
        "and nothing of the band stays on it"
    );
    // An index among the unpinned members is brought back into the pins.
    let last = Target { index: Some(4), ..into("g1", &machine()) };
    run(&mut doc, vec![Op::Move { items: vec![ws("w9")], to: last }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w0", "w9", "w1", "w2"]);
    assert!(pinned(&doc, "w9"));
    assert!(list(&doc, PINNED_SECTION_ID, None).is_empty());
    // Into a group with no pin: the first row.
    run(&mut doc, vec![Op::Pin { items: vec![ws("w9")] }]);
    assert!(pinned(&doc, "w9"), "Pin on a pinned member changes nothing");
    run(&mut doc, vec![Op::Move { items: vec![ws("w9")], to: into("g2", &machine()) }]);
    assert_eq!(list(&doc, &machine(), Some("g2")), ["w9", "w4", "w5"]);
}

#[test]
fn a_band_group_moved_into_a_group_does_not_pin_its_members() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec!["g2".into()] }]);
    run(&mut doc, vec![Op::Move { items: vec!["g2".into()], to: into("g1", &machine()) }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2", "w3", "g2"]);
    let group = doc.item("g2").unwrap();
    assert!(!group.pinned_in_group(), "a group has no pin inside a group");
    assert!(unmarked(&doc, "w4") && unmarked(&doc, "w5"));
}

#[test]
fn a_new_workspace_adopted_into_a_pinned_group_is_not_pinned() {
    let mut doc = fixture();
    pin(&mut doc, &["w5"]);
    run(&mut doc, vec![Op::Pin { items: vec!["g2".into()] }]);
    let to = Target { index: Some(0), ..into("g2", PINNED_SECTION_ID) };
    run(&mut doc, vec![Op::Adopt { refs: vec![reference("w7")], to: Some(to) }]);
    assert_eq!(
        list(&doc, PINNED_SECTION_ID, Some("g2")),
        ["w5", "w7", "w4"],
        "under the group's pins"
    );
    assert!(unmarked(&doc, "w7"), "a row made in a pinned group was never a band row");
}

#[test]
fn a_group_made_from_band_rows_holds_them_pinned() {
    let mut doc = fixture();
    run(&mut doc, vec![Op::Pin { items: vec![ws("w0"), ws("w9")] }]);
    // Two band rows grouped where the first sits.
    run(&mut doc, vec![group("g3", &["w0", "w9"], None)]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, None), ["g3"]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, Some("g3")), ["w0", "w9"]);
    assert!(pinned(&doc, "w0") && pinned(&doc, "w9"), "grouping does not unpin");
    // A list row joins unpinned, under them.
    let first = Target { index: Some(0), ..into("g3", PINNED_SECTION_ID) };
    run(&mut doc, vec![Op::Move { items: vec![ws("w1")], to: first }]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, Some("g3")), ["w0", "w9", "w1"]);
    assert!(unmarked(&doc, "w1"));
}

#[test]
fn ungroup_of_a_subgroup_keeps_a_pinned_member_pinned_in_the_parent() {
    let mut doc = fixture();
    run(&mut doc, vec![group("inner", &["w2", "w3"], Some(into("g1", &machine())))]);
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::GroupUngroup { id: "inner".into() }]);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w1", "w2"]);
    assert!(pinned(&doc, "w3"), "it joined a group, so it is still pinned there");
}

#[test]
fn undo_of_a_pin_in_a_group_puts_the_row_back_unpinned() {
    let mut doc = fixture();
    let before = doc.to_parts();
    let inverse = pin(&mut doc, &["w3"]);
    apply_rows(&mut doc, &inverse);
    assert_eq!(doc.to_parts(), before);
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2", "w3"]);
}

#[test]
fn undo_of_an_unpin_in_a_group_puts_the_pin_back_at_its_place() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    pin(&mut doc, &["w2"]);
    let before = doc.to_parts();
    let inverse = unpin(&mut doc, &["w3"]);
    apply_rows(&mut doc, &inverse);
    assert_eq!(doc.to_parts(), before);
}

#[test]
fn a_pin_in_a_group_survives_a_save_and_load() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    let (sections, items) = doc.to_parts();
    let text = serde_json::to_string(&(sections, items)).unwrap();
    let (sections, items): (Vec<Section>, Vec<Item>) = serde_json::from_str(&text).unwrap();
    let loaded = Doc::from_parts(doc.revision, sections, items);
    check(&loaded).expect("the loaded document passes the invariants");
    assert_eq!(list(&loaded, &machine(), Some("g1")), ["w3", "w1", "w2"]);
    assert!(pinned(&loaded, "w3"));
    assert_eq!(
        loaded.item(&ws("w3")).unwrap().extra.get(PINNED_IN_GROUP_KEY),
        Some(&Value::Bool(true)),
        "the mark is the key the document has always carried"
    );
}

#[test]
fn archiving_a_pinned_member_unpins_it_and_pin_brings_it_back_first() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    run(&mut doc, vec![Op::Archive { items: vec![ws("w3")] }]);
    assert!(unmarked(&doc, "w3"), "an archived row is not pinned");
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2", "w3"]);
    pin(&mut doc, &["w3"]);
    let item = doc.item(&ws("w3")).unwrap();
    assert!(!item.archived() && item.pinned_in_group(), "a pin is not archived");
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w3", "w1", "w2"]);
}

#[test]
fn closing_a_pinned_member_follows_its_section_like_its_siblings() {
    let mut doc = fixture();
    pin(&mut doc, &["w3"]);
    // A machine section does not keep closed rows: the pinned member goes as any member does.
    run(&mut doc, vec![Op::Close { refs: vec![reference("w3")] }]);
    assert!(doc.item(&ws("w3")).is_none());
    assert_eq!(list(&doc, &machine(), Some("g1")), ["w1", "w2"]);
    // In a pinned group every member is kept when it closes, pinned or not.
    pin(&mut doc, &["w5"]);
    run(&mut doc, vec![Op::Pin { items: vec!["g2".into()] }]);
    run(&mut doc, vec![Op::Close { refs: vec![reference("w5"), reference("w4")] }]);
    assert_eq!(list(&doc, PINNED_SECTION_ID, Some("g2")), ["w5", "w4"]);
    assert!(pinned(&doc, "w5"), "and it keeps its pin while closed");
}

#[test]
fn a_link_in_a_group_still_pins_to_the_band() {
    // Links, tabs and apps have no pin of their own inside a group: the Pinned band holds them.
    let mut doc = fixture();
    let link = NewItem {
        id: Some("l1".into()),
        body: Body::Url { url: "https://a.example".into(), title: None, icon_url: None },
        shows_label: true,
        span: None,
        extra: serde_json::Map::new(),
    };
    run(&mut doc, vec![Op::ItemAdd { item: link, to: into("g1", &machine()) }]);
    run(&mut doc, vec![Op::Pin { items: vec!["l1".into()] }]);
    let item = doc.item("l1").unwrap();
    assert_eq!((item.section.as_str(), item.parent.as_deref()), (PINNED_SECTION_ID, None));
    assert!(!item.extra.contains_key(PINNED_IN_GROUP_KEY));
}
