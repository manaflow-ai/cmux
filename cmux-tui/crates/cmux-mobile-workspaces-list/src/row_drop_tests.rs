//! Each case of cmux-next-ios/docs/workspace-drag-reorder.md that the plan decides: the gap as
//! the phone names it, planned on a document of the daemon's own types, then the ops applied by
//! the Mac's reducer (as the Mac does on `sidebar.apply`) and the Mac's display order read back.

use cmux_layout_reducer::sidebar_doc::reduce::apply_in_place;
use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Item, Section, WorkspaceRef, group_item_id, machine_section_id, order_key,
    workspace_item_id,
};
use serde_json::{Value, json};

use super::*;

const S1: &str = "S1";
const S2: &str = "S2";

fn ws(session: &str, name: &str) -> String {
    workspace_item_id(&WorkspaceRef::new(session, name))
}

fn group(name: &str) -> String {
    group_item_id(name)
}

/// One top-level entry of a fixture: a workspace, or a group with its members.
enum Row<'a> {
    W(&'a str),
    G { name: &'a str, members: &'a [&'a str], folded: bool },
}
use Row::{G, W};

/// Pinned: `band` in the Pinned section; `rows` in S1's machine section; `pinned_members` pinned
/// inside their groups; `archived` groups archived; S2 holds `x1`, `x2`.
fn doc_with(band: &[&str], rows: &[Row], pinned_members: &[&str], archived: &[&str]) -> Doc {
    let mut sections = vec![Section::pinned(), Section::machine(S1), Section::machine(S2)];
    for (section, key) in sections.iter_mut().zip(order_key::spread(3)) {
        section.order = key;
    }
    let mut items = Vec::new();
    for (name, key) in band.iter().zip(order_key::spread(band.len())) {
        let mut item = Item::workspace(WorkspaceRef::new(S1, name), "sec_pinned");
        item.order = key;
        items.push(item);
    }
    let machine = machine_section_id(S1);
    for (row, key) in rows.iter().zip(order_key::spread(rows.len())) {
        match row {
            W(name) => {
                let mut item = Item::workspace(WorkspaceRef::new(S1, name), &machine);
                item.order = key;
                items.push(item);
            }
            G { name, members, folded } => {
                let mut item = Item::new(
                    &group(name),
                    &machine,
                    Body::Group {
                        name: name.to_string(),
                        color: None,
                        icon: None,
                        collapsed: *folded,
                        profile: None,
                    },
                );
                item.order = key;
                if archived.contains(name) {
                    item.extra.insert("archived".into(), json!(true));
                }
                items.push(item);
                for (member, key) in members.iter().zip(order_key::spread(members.len())) {
                    let mut item = Item::workspace(WorkspaceRef::new(S1, member), &machine);
                    item.parent = Some(group(name));
                    item.order = key;
                    if pinned_members.contains(member) {
                        item.extra.insert("pinned".into(), json!(true));
                    }
                    items.push(item);
                }
            }
        }
    }
    let other = machine_section_id(S2);
    for (name, key) in ["x1", "x2"].iter().zip(order_key::spread(2)) {
        let mut item = Item::workspace(WorkspaceRef::new(S2, name), &other);
        item.order = key;
        items.push(item);
    }
    Doc::from_parts(7, sections, items)
}

/// S1: w1, GA [a1 a2 a3], w2, GF (folded) [f1 f2], GE (empty), w3, w4.
fn base() -> Doc {
    doc_with(
        &["p1", "p2", "p3"],
        &[
            W("w1"),
            G { name: "GA", members: &["a1", "a2", "a3"], folded: false },
            W("w2"),
            G { name: "GF", members: &["f1", "f2"], folded: true },
            G { name: "GE", members: &[], folded: false },
            W("w3"),
            W("w4"),
        ],
        &[],
        &[],
    )
}

fn reply(doc: &Doc) -> Vec<u8> {
    serde_json::to_vec(&json!({"ok": true, "result": doc})).unwrap()
}

/// A section's rows in the Mac's display order: `name`, a group as `GA:`, a member as `GA/a1`.
fn outline(doc: &Doc, section: &str) -> Vec<String> {
    let short = |item: &Item| match &item.body {
        Body::Workspace { reference } => reference.workspace_id.clone(),
        Body::Group { name, .. } => format!("{name}:"),
        _ => item.id.clone(),
    };
    let mut out = Vec::new();
    for item in doc.children(section, None) {
        out.push(short(item));
        if item.body.is_group() {
            let name = short(item);
            for child in doc.children(section, Some(item.id.as_str())) {
                out.push(format!("{}/{}", name.trim_end_matches(':'), short(child)));
            }
        }
    }
    out
}

fn s1(doc: &Doc) -> Vec<String> {
    outline(doc, &machine_section_id(S1))
}

fn neighbor(id: impl Into<String>) -> Neighbor {
    Neighbor { id: id.into(), ..Default::default() }
}

fn row(id: String) -> Option<Neighbor> {
    Some(neighbor(id))
}

fn header(name: &str, open: bool) -> Option<Neighbor> {
    // The phone keeps a group's id without `itm_g_`.
    Some(Neighbor { header: true, open, ..neighbor(name) })
}

fn drop(item: String, above: Option<Neighbor>, below: Option<Neighbor>) -> DropRequest {
    DropRequest { item, above, below, ..Default::default() }
}

/// Plans `request` on `doc`, applies its ops with the reducer (the Mac's `sidebar.apply`) and
/// checks the predicted document is the one the Mac ends with. Returns the Mac's document.
fn moved(doc: &Doc, request: &DropRequest) -> Doc {
    match plan(&reply(doc), &[], request, "k1") {
        Outcome::Move { ops, document, .. } => {
            let mut mac = doc.clone();
            apply_in_place(&mut mac, &ops, &mut String::new).expect("the Mac applies the ops");
            let predicted: Value = serde_json::from_slice(&document).unwrap();
            let predicted: Doc = serde_json::from_value(predicted["result"].clone()).unwrap();
            assert_eq!(
                outline(&predicted, &machine_section_id(S1)),
                s1(&mac),
                "predicted order is the Mac's"
            );
            assert_eq!(outline(&predicted, "sec_pinned"), outline(&mac, "sec_pinned"));
            mac
        }
        other => panic!("not a move: {other:?}"),
    }
}

fn refused(doc: &Doc, request: &DropRequest) -> String {
    match plan(&reply(doc), &[], request, "k1") {
        Outcome::Refused(code) => code,
        other => panic!("not refused: {other:?}"),
    }
}

fn strs(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

#[test]
fn top_to_bottom() {
    let mac = moved(&base(), &drop(ws(S1, "w1"), row(ws(S1, "w4")), None));
    assert_eq!(
        s1(&mac),
        strs(&[
            "GA:", "GA/a1", "GA/a2", "GA/a3", "w2", "GF:", "GF/f1", "GF/f2", "GE:", "w3", "w4",
            "w1"
        ])
    );
}

#[test]
fn bottom_to_top() {
    let mac = moved(&base(), &drop(ws(S1, "w4"), None, row(ws(S1, "w1"))));
    assert_eq!(s1(&mac)[..2], strs(&["w4", "w1"]));
}

#[test]
fn boundary_upper_half_joins_group() {
    let mut request = drop(ws(S1, "w4"), row(ws(S1, "a3")), row(ws(S1, "w2")));
    request.inner = true;
    let mac = moved(&base(), &request);
    assert_eq!(s1(&mac)[..6], strs(&["w1", "GA:", "GA/a1", "GA/a2", "GA/a3", "GA/w4"]));
}

#[test]
fn boundary_lower_half_leaves_group() {
    // a2 out of GA, into the gap between a3 and w2.
    let mac = moved(&base(), &drop(ws(S1, "a2"), row(ws(S1, "a3")), row(ws(S1, "w2"))));
    assert_eq!(s1(&mac)[..6], strs(&["w1", "GA:", "GA/a1", "GA/a3", "a2", "w2"]));
}

#[test]
fn under_header_is_first_member() {
    let mac = moved(&base(), &drop(ws(S1, "w3"), header("GA", true), row(ws(S1, "a1"))));
    assert_eq!(s1(&mac)[..3], strs(&["w1", "GA:", "GA/w3"]));
}

#[test]
fn under_header_after_pinned_members() {
    let doc = doc_with(
        &[],
        &[W("w1"), G { name: "GA", members: &["a1", "a2", "a3"], folded: false }],
        &["a1"],
        &[],
    );
    let mac = moved(&doc, &drop(ws(S1, "w1"), header("GA", true), row(ws(S1, "a1"))));
    // The reducer keeps pinned members first: the row lands right under them.
    assert_eq!(s1(&mac), strs(&["GA:", "GA/a1", "GA/w1", "GA/a2", "GA/a3"]));
}

#[test]
fn into_header_appends() {
    let mut request = drop(ws(S1, "w1"), None, None);
    request.into = Some("GA".into());
    let mac = moved(&base(), &request);
    assert_eq!(s1(&mac)[..5], strs(&["GA:", "GA/a1", "GA/a2", "GA/a3", "GA/w1"]));
    // And a folded one.
    let mut request = drop(ws(S1, "w1"), None, None);
    request.into = Some("GF".into());
    let mac = moved(&base(), &request);
    assert!(s1(&mac).contains(&"GF/w1".to_string()));
    assert_eq!(
        s1(&mac).iter().position(|r| r == "GF/w1"),
        s1(&mac).iter().position(|r| r == "GF/f2").map(|i| i + 1)
    );
}

#[test]
fn under_collapsed_header_is_after_group() {
    let mac = moved(&base(), &drop(ws(S1, "w1"), header("GF", false), header("GE", true)));
    let rows = s1(&mac);
    let at = rows.iter().position(|r| r == "w1").unwrap();
    assert_eq!(rows[at - 1], "GF/f2");
    assert_eq!(rows[at + 1], "GE:");
}

#[test]
fn into_empty_group() {
    // The gap under an open empty group's header.
    let mac = moved(&base(), &drop(ws(S1, "w1"), header("GE", true), row(ws(S1, "w3"))));
    assert!(s1(&mac).contains(&"GE/w1".to_string()));
}

#[test]
fn last_member_leaves_group_stays() {
    let doc = doc_with(
        &[],
        &[W("w1"), G { name: "GA", members: &["a1"], folded: false }, W("w2")],
        &[],
        &[],
    );
    let mac = moved(&doc, &drop(ws(S1, "a1"), row(ws(S1, "w2")), None));
    assert_eq!(s1(&mac), strs(&["w1", "GA:", "w2", "a1"]));
}

#[test]
fn between_groups() {
    let doc = doc_with(
        &[],
        &[
            G { name: "GA", members: &["a1", "a2"], folded: false },
            G { name: "GB", members: &["b1"], folded: false },
            W("w1"),
        ],
        &[],
        &[],
    );
    // Lower half: before GB at the top level.
    let mac = moved(&doc, &drop(ws(S1, "w1"), row(ws(S1, "a2")), header("GB", true)));
    assert_eq!(s1(&mac), strs(&["GA:", "GA/a1", "GA/a2", "w1", "GB:", "GB/b1"]));
    // Upper half: into GA.
    let mut request = drop(ws(S1, "w1"), row(ws(S1, "a2")), header("GB", true));
    request.inner = true;
    let mac = moved(&doc, &request);
    assert_eq!(s1(&mac), strs(&["GA:", "GA/a1", "GA/a2", "GA/w1", "GB:", "GB/b1"]));
}

#[test]
fn within_group() {
    let mac = moved(&base(), &drop(ws(S1, "a1"), row(ws(S1, "a2")), row(ws(S1, "a3"))));
    assert_eq!(s1(&mac)[1..5], strs(&["GA:", "GA/a2", "GA/a1", "GA/a3"]));
}

#[test]
fn into_archived_group_stays_archived() {
    let doc =
        doc_with(&[], &[W("w1"), G { name: "GA", members: &["a1"], folded: false }], &[], &["GA"]);
    let mut request = drop(ws(S1, "w1"), None, None);
    request.into = Some("GA".into());
    let mac = moved(&doc, &request);
    assert_eq!(s1(&mac), strs(&["GA:", "GA/a1", "GA/w1"]));
    assert!(
        mac.item(&group_item_id("GA")).unwrap().archived(),
        "the group stays archived (the Mac's drag)"
    );
}

#[test]
fn pinned_reorder() {
    let mac = moved(&base(), &drop(ws(S1, "p1"), row(ws(S1, "p3")), None));
    assert_eq!(outline(&mac, "sec_pinned"), strs(&["p2", "p3", "p1"]));
}

#[test]
fn a_drag_never_pins_or_unpins() {
    assert_eq!(
        refused(&base(), &drop(ws(S1, "p1"), row(ws(S1, "w1")), row(ws(S1, "w2")))),
        "pinned"
    );
    assert_eq!(
        refused(&base(), &drop(ws(S1, "w1"), row(ws(S1, "p1")), row(ws(S1, "p2")))),
        "pinned"
    );
}

#[test]
fn pinned_member_side() {
    let doc = doc_with(
        &[],
        &[W("w1"), G { name: "GA", members: &["a1", "a2", "a3"], folded: false }],
        &["a1", "a2"],
        &[],
    );
    // An unpinned row aimed between the pinned members lands under them.
    let mac = moved(&doc, &drop(ws(S1, "w1"), row(ws(S1, "a1")), row(ws(S1, "a2"))));
    assert_eq!(s1(&mac), strs(&["GA:", "GA/a1", "GA/a2", "GA/w1", "GA/a3"]));
    // A pinned member reorders among them.
    let mac = moved(&doc, &drop(ws(S1, "a2"), header("GA", true), row(ws(S1, "a1"))));
    assert_eq!(s1(&mac)[..3], strs(&["w1", "GA:", "GA/a2"]));
}

#[test]
fn another_machines_rows_refuse() {
    assert_eq!(
        refused(&base(), &drop(ws(S1, "w1"), row(ws(S2, "x1")), row(ws(S2, "x2")))),
        "cross_machine"
    );
}

#[test]
fn single_row_unchanged() {
    let doc = doc_with(&[], &[W("w1")], &[], &[]);
    assert_eq!(
        plan(&reply(&doc), &[], &drop(ws(S1, "w1"), None, None), "k"),
        Outcome::Refused("no_neighbor".into())
    );
    assert_eq!(
        plan(&reply(&doc), &[], &drop(ws(S1, "w1"), row(ws(S1, "w1")), None), "k"),
        Outcome::Unchanged
    );
}

#[test]
fn same_spot_unchanged() {
    // w2 dropped back into its own gap (between GA's last member and GF's header).
    let doc = base();
    assert_eq!(
        plan(&reply(&doc), &[], &drop(ws(S1, "w2"), row(ws(S1, "a3")), header("GF", false)), "k"),
        Outcome::Unchanged
    );
    // w3 dropped right above w4 (under GE's open, empty header): into GE, a move.
    assert!(matches!(
        plan(&reply(&doc), &[], &drop(ws(S1, "w3"), header("GE", true), row(ws(S1, "w4"))), "k"),
        Outcome::Move { .. }
    ));
}

#[test]
fn own_place_changes_group() {
    // The group's last member dropped at its own place, lower half: it leaves the group and stays
    // where it is (dogfood 2026-12-21: this drop moved nothing on the phone and was never sent).
    let mac = moved(&base(), &drop(ws(S1, "a3"), row(ws(S1, "a2")), row(ws(S1, "w2"))));
    assert_eq!(s1(&mac)[..6], strs(&["w1", "GA:", "GA/a1", "GA/a2", "a3", "w2"]));
    // The loose row under the group, upper half of its own place: it joins the group.
    let mut request = drop(ws(S1, "w2"), row(ws(S1, "a3")), header("GF", false));
    request.inner = true;
    let mac = moved(&base(), &request);
    assert_eq!(s1(&mac)[..6], strs(&["w1", "GA:", "GA/a1", "GA/a2", "GA/a3", "GA/w2"]));
}

#[test]
fn vanished_neighbour() {
    // The row above the gap was closed on the Mac: the row below places the drop.
    let mac = moved(&base(), &drop(ws(S1, "w1"), row(ws(S1, "gone")), row(ws(S1, "w4"))));
    let rows = s1(&mac);
    assert_eq!(rows[rows.len() - 2..], strs(&["w1", "w4"]));
    // Both gone: nothing is sent.
    assert_eq!(
        refused(&base(), &drop(ws(S1, "w1"), row(ws(S1, "gone")), row(ws(S1, "gone2")))),
        "no_neighbor"
    );
}

#[test]
fn dragged_row_gone_is_refused() {
    assert_eq!(refused(&base(), &drop(ws(S1, "gone"), row(ws(S1, "w4")), None)), "unknown_item");
}

fn ops_of(outcome: Outcome) -> (Vec<Op>, Vec<u8>) {
    match outcome {
        Outcome::Move { ops, document, .. } => (ops, document),
        other => panic!("not a move: {other:?}"),
    }
}

fn doc_of(reply: &[u8]) -> Doc {
    let value: Value = serde_json::from_slice(reply).unwrap();
    serde_json::from_value(value["result"].clone()).unwrap()
}

#[test]
fn two_pending_drops() {
    let doc = base();
    let (first, _) =
        ops_of(plan(&reply(&doc), &[], &drop(ws(S1, "w1"), row(ws(S1, "w4")), None), "k1"));
    let pending = vec![Pending { key: "k1".into(), ops: first.clone() }];
    // The second drop is made on the list that shows the first.
    let (second, shown) =
        ops_of(plan(&reply(&doc), &pending, &drop(ws(S1, "w4"), row(ws(S1, "w1")), None), "k2"));
    assert_eq!(s1(&doc_of(&shown))[s1(&doc_of(&shown)).len() - 2..], strs(&["w1", "w4"]));
    // The Mac applies both, in order: the same order.
    let mut mac = doc.clone();
    apply_in_place(&mut mac, &first, &mut String::new).unwrap();
    apply_in_place(&mut mac, &second, &mut String::new).unwrap();
    assert_eq!(s1(&mac), s1(&doc_of(&shown)));
    // The first refused: the second alone still lands where it was dropped.
    let pending = vec![Pending { key: "k2".into(), ops: second }];
    let (shown, dropped) = overlay(&reply(&doc), &pending).unwrap();
    assert!(dropped.is_empty());
    // w4 right after w1, which is first again.
    assert_eq!(s1(&doc_of(&shown))[..2], strs(&["w1", "w4"]));
}

#[test]
fn pending_replayed_over_mac_change() {
    let doc = base();
    let (ops, _) =
        ops_of(plan(&reply(&doc), &[], &drop(ws(S1, "w1"), row(ws(S1, "w4")), None), "k1"));
    // Meanwhile the Mac moves w3 to the top (its own change, a later revision).
    let mut mac = doc.clone();
    let lift = moved(&doc, &drop(ws(S1, "w3"), None, row(ws(S1, "w1"))));
    mac = Doc::from_parts(8, mac.sections().to_vec(), lift.to_parts().1);
    let (shown, dropped) = overlay(&reply(&mac), &[Pending { key: "k1".into(), ops }]).unwrap();
    assert!(dropped.is_empty());
    let rows = s1(&doc_of(&shown));
    assert_eq!(rows.first().unwrap(), "w3", "the Mac's change shows");
    assert_eq!(rows.last().unwrap(), "w1", "the phone's drop stays on top of it");
}

#[test]
fn a_pending_drop_whose_row_is_gone_is_dropped() {
    let doc = base();
    let (ops, _) =
        ops_of(plan(&reply(&doc), &[], &drop(ws(S1, "w1"), row(ws(S1, "w4")), None), "k1"));
    let without = doc_with(&["p1", "p2", "p3"], &[W("w2"), W("w3"), W("w4")], &[], &[]);
    let (shown, dropped) = overlay(&reply(&without), &[Pending { key: "k1".into(), ops }]).unwrap();
    assert_eq!(dropped, vec!["k1".to_string()]);
    assert_eq!(s1(&doc_of(&shown)), strs(&["w2", "w3", "w4"]));
}

/// `base()` with a pinned group PG [g1 g2] in the Pinned section after p3, as the Mac pins a group.
fn with_pinned_group() -> Doc {
    let mut items: Vec<Item> = base().items_unordered().cloned().collect();
    let mut header = Item::new(
        &group("PG"),
        "sec_pinned",
        Body::Group { name: "PG".into(), color: None, icon: None, collapsed: false, profile: None },
    );
    header.order = "zz".into();
    items.push(header);
    for (member, key) in ["g1", "g2"].iter().zip(order_key::spread(2)) {
        let mut item = Item::workspace(WorkspaceRef::new(S1, member), "sec_pinned");
        item.parent = Some(group("PG"));
        item.order = key;
        items.push(item);
    }
    let base = base();
    Doc::from_parts(7, base.sections().to_vec(), items)
}

#[test]
fn over_a_pinned_group_is_the_pinned_band() {
    let doc = with_pinned_group();
    // The phone draws PG first in the Workspaces part. Over its header is the Pinned band's top
    // level: a Workspaces row would pin there, refused, so the phone forbids that gap while dragging.
    assert_eq!(refused(&doc, &drop(ws(S1, "w2"), None, header("PG", true))), "pinned");
    // Among its members the row joins the group, as on the Mac.
    let mac = moved(&doc, &drop(ws(S1, "w2"), row(ws(S1, "g1")), row(ws(S1, "g2"))));
    assert_eq!(
        outline(&mac, "sec_pinned"),
        strs(&["p1", "p2", "p3", "PG:", "PG/g1", "PG/w2", "PG/g2"])
    );
}
