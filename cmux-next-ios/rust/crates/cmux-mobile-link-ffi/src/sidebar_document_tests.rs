//! The phone reads the Mac's sidebar document as the Mac draws it
//! (https://github.com/manaflow-ai/cmux/issues/68902).

use cmux_layout_reducer::sidebar_doc::project::{Node, project};
use cmux_layout_reducer::sidebar_doc::view::{LiveWorkspace, ViewRequest, view};
use serde_json::{Value, json};

use super::*;
use crate::workspace_arrangement::{ArrangementInput, ArrangementWorkspace, workspace_arrangement_apply};

const REG: &str = "reg";

fn ws_item(id: &str, section: &str, order: &str, parent: Option<&str>) -> Value {
    let mut item = json!({
        "id": format!("itm_w_{REG}_{id}"),
        "section": section,
        "order": order,
        "body": {"type": "workspace", "ref": {"session_id": REG, "workspace_id": id}},
    });
    if let Some(parent) = parent {
        item["parent"] = json!(parent);
    }
    item
}

fn group_item(id: &str, name: &str, order: &str) -> Value {
    json!({
        "id": id, "section": "sec_m_reg", "order": order,
        "body": {"type": "group", "name": name, "color": "blue", "collapsed": false, "profile": "default"},
    })
}

fn section(id: &str, kind: Value, region: &str, order: &str, keeps_closed: bool) -> Value {
    json!({"id": id, "kind": kind, "region": region, "order": order, "keeps_closed": keeps_closed})
}

/// The shape seen on the owner's Mac: Pinned in its own order, a migrated
/// group (`itm_g_`) and a group made on the document, members whose order
/// differs from the old personal index, and a group placed between rows.
fn reply() -> String {
    json!({"ok": true, "result": {
        "revision": "12705",
        "sections": [
            section("sec_top", json!({"type": "builtin"}), "top", "A", false),
            section("sec_pinned", json!({"type": "pinned"}), "top", "K", true),
            section("sec_m_reg", json!({"type": "machine", "session_id": REG}), "middle", "U", false),
        ],
        "items": [
            {"id": "itm_home", "section": "sec_top", "order": "V", "body": {"type": "app", "id": "cmux/home"}},
            // Pinned: "W" before "a" (byte order), so ws_p2 draws first.
            ws_item("ws_p1", "sec_pinned", "a", None),
            ws_item("ws_p2", "sec_pinned", "W", None),
            ws_item("ws_a", "sec_m_reg", "0a", None),
            ws_item("ws_b", "sec_m_reg", "0b", None),
            group_item("grp_new", "made here", "0c"),
            ws_item("ws_g2", "sec_m_reg", "b", Some("grp_new")),
            ws_item("ws_g1", "sec_m_reg", "a", Some("grp_new")),
            ws_item("ws_c", "sec_m_reg", "0d", None),
            group_item("itm_g_grp_old", "migrated", "0e"),
            ws_item("ws_h", "sec_m_reg", "a", Some("itm_g_grp_old")),
            ws_item("ws_d", "sec_m_reg", "0f", None),
        ],
    }})
    .to_string()
}

#[test]
fn reads_pins_rows_and_groups_in_drawn_order() {
    let doc = sidebar_document(reply()).expect("a document");
    assert_eq!(doc.revision, "12705");
    let pins: Vec<&str> = doc.pins.iter().map(|p| p.value.as_str()).collect();
    assert_eq!(pins, vec!["reg:ws_p2", "reg:ws_p1"]);
    assert_eq!(doc.pins[0].item_id, "itm_w_reg_ws_p2");
    let mine = &doc.machines[REG];
    let rows: Vec<(&str, Option<&str>)> =
        mine.rows.iter().map(|r| (r.resource_id.as_str(), r.group.as_deref())).collect();
    assert_eq!(
        rows,
        vec![
            ("ws_a", None),
            ("ws_b", None),
            ("ws_g1", Some("grp_new")),
            ("ws_g2", Some("grp_new")),
            ("ws_c", None),
            ("ws_h", Some("grp_old")),
            ("ws_d", None),
        ]
    );
    let groups: Vec<(&str, &str, i64)> =
        mine.groups.iter().map(|g| (g.id.as_str(), g.name.as_str(), g.index)).collect();
    assert_eq!(groups, vec![("grp_new", "made here", 0), ("grp_old", "migrated", 1)]);
    assert_eq!(doc.items.get("reg:ws_h").map(String::as_str), Some("itm_w_reg_ws_h"));
}

#[test]
fn not_a_document_is_none() {
    assert!(sidebar_document(r#"{"ok":true,"result":{}}"#.into()).is_none());
    assert!(sidebar_document(r#"{"ok":false,"error":{"code":"x"}}"#.into()).is_none());
    assert!(sidebar_document("not json".into()).is_none());
}

/// The parity test: what the phone draws for this Mac (the document read
/// here, then `workspace_arrangement_apply`) is what the Mac's own list draws
/// from the same document (the reducer's `view` and `project`, the rows and
/// nodes `SidebarMirror` hands the Mac's sidebar): the same Pinned in the same
/// order, the same workspaces in the same order, each in the same group.
#[test]
fn the_phone_draws_what_the_mac_draws() {
    let text = reply();
    let phone_doc = sidebar_document(text.clone()).unwrap();
    let mine = phone_doc.machines[REG].clone();
    // The phone's tree, in an order unlike the Mac's (the daemon's), plus a
    // new workspace the document does not place yet.
    let tree = ["ws_d", "ws_h", "ws_p1", "ws_c", "ws_g2", "ws_b", "ws_new", "ws_a", "ws_g1", "ws_p2"];
    let places = workspace_arrangement_apply(ArrangementInput {
        workspaces: tree
            .iter()
            .map(|id| ArrangementWorkspace { id: format!("k_{id}"), resource_id: Some((*id).into()) })
            .collect(),
        registry_id: Some(REG.into()),
        // A stale legacy flag must not pin anything.
        legacy_pinned: vec!["k_ws_a".into()],
        rows: Some(Vec::new()),
        pins: Some(phone_doc.pins),
        groups: mine.groups,
        document_rows: Some(mine.rows),
    });
    let mut phone_pinned: Vec<(i64, &str)> = tree
        .iter()
        .zip(&places)
        .filter(|(_, p)| p.is_pinned)
        .map(|(id, p)| (p.pin_index.unwrap(), *id))
        .collect();
    phone_pinned.sort();
    let mut phone_list: Vec<(i64, &str, Option<String>)> = tree
        .iter()
        .zip(&places)
        .filter(|(_, p)| !p.is_pinned)
        .map(|(id, p)| (p.sidebar_index, *id, p.group.clone()))
        .collect();
    phone_list.sort();

    // The Mac: the same document, its live workspaces, one window.
    let value: Value = serde_json::from_str(&text).unwrap();
    let doc: Doc = serde_json::from_value(value["result"].clone()).unwrap();
    let live = tree
        .iter()
        .map(|id| LiveWorkspace { session_id: REG.into(), workspace_id: (*id).into(), title: None })
        .collect();
    let rows = view(&doc, &ViewRequest { live, ..ViewRequest::default() });
    let projection = project(&doc, &rows);
    let mac_pinned: Vec<&str> = rows
        .iter()
        .filter(|r| r.section == PINNED_SECTION_ID)
        .filter_map(|r| r.reference.as_ref().map(|r| r.workspace_id.as_str()))
        .collect();
    let mut mac_list: Vec<(String, Option<String>)> = Vec::new();
    for node in &projection.machines[REG] {
        match node {
            Node::Workspace { reference, .. } => mac_list.push((reference.workspace_id.clone(), None)),
            Node::Group { group } => mac_list.extend(
                group
                    .members
                    .iter()
                    .map(|m| (m.reference.workspace_id.clone(), Some(legacy_group_id(&group.id)))),
            ),
            Node::Link { .. } => {}
        }
    }
    // The Mac lists an unplaced workspace after its placed rows.
    mac_list.extend(projection.unplaced.iter().map(|r| (r.workspace_id.clone(), None)));

    assert_eq!(phone_pinned.iter().map(|(_, id)| *id).collect::<Vec<_>>(), mac_pinned);
    assert_eq!(
        phone_list.into_iter().map(|(_, id, group)| (id.to_string(), group)).collect::<Vec<_>>(),
        mac_list
    );
}

#[test]
fn an_unplaced_workspace_goes_above_the_archived_tail() {
    let row = |id: &str, archived: bool| DocumentRow { resource_id: id.into(), group: None, archived };
    let rows = vec![row("a", false), row("b", false), row("old", true)];
    let places = apply_document(&rows, &[Some("old"), Some("new"), Some("a"), None, Some("b")]);
    let index: Vec<i64> = places.iter().map(|p| p.0).collect();
    // a=0, b=1, then the unplaced in daemon order (new, the one without an id), then the tail.
    assert_eq!(index, vec![4, 2, 0, 3, 1]);
}
