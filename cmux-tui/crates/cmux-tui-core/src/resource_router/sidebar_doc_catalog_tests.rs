//! `sidebar.get` answers with the reducer's own `Section` and `Item` values,
//! serialized, and the router checks that answer against the embedded catalog
//! (`SidebarDocSnapshot`, `extra: false`). A field the reducer writes that the
//! catalog does not list makes every `sidebar.get` fail with
//! `operation.failed` ("operation result violates the embedded catalog"), and
//! the app's sidebar document never loads: on Leo's NIGHTLY a machine section
//! made a remote group (`host_group: true`, added to the reducer in ec3953e0
//! without the catalog) left Pinned rows with no Unpin and no row menu.
//!
//! The detector: each test below builds a value with every field set, and
//! destructures it with no `..`, so a new field on `Section` or `Item` does not
//! compile until it is set here, and then fails here until the catalog lists
//! it (cmux-tui/spec/resource-operations-v2.json).

use cmux_layout_reducer::sidebar_doc::{
    Body, Item, Region, Section, SectionKind, WorkspaceRef, workspace_item_id,
};
use serde_json::{Value, json};

use super::*;

fn a_section_with_every_field() -> Section {
    let mut section = Section::new(
        "sec_m_mini",
        SectionKind::Machine { session_id: "mini".into() },
        Region::Middle,
    );
    let Section {
        id: _,
        kind: _,
        title,
        shows_title: _,
        region: _,
        look: _,
        arrangement: _,
        align: _,
        gap,
        columns,
        max_rows,
        scroll: _,
        room,
        order,
        keeps_closed,
        host_group,
        host_group_opt_out,
        extra,
    } = &mut section;
    *title = Some("Mini".into());
    *gap = Some(4);
    *columns = Some(2);
    *max_rows = Some(5);
    *room = Some("room_1".into());
    *order = "a0".into();
    *keeps_closed = true;
    // Both set only to put both keys on the wire; the reducer never stores both.
    *host_group = true;
    *host_group_opt_out = true;
    extra.insert("newer_client_key".into(), json!(1));
    section
}

fn an_item_with_every_field() -> Item {
    let reference = WorkspaceRef::new("mini", "ws_1");
    let mut item = Item::workspace(reference.clone(), "sec_m_mini");
    let Item { id: _, section: _, parent, order, body, shows_label, span, extra } = &mut item;
    *parent = Some("grp_1".into());
    *order = "a0".into();
    *body = Body::Workspace { reference };
    *shows_label = false;
    *span = Some(2);
    extra.insert("newer_client_key".into(), json!(1));
    item
}

fn snapshot(sections: Vec<Value>, items: Vec<Value>) -> Value {
    json!({"revision": "1", "sections": sections, "items": items})
}

#[test]
fn every_field_a_section_writes_is_in_the_catalog() {
    let section = serde_json::to_value(a_section_with_every_field()).unwrap();
    assert_eq!(section["host_group"], true, "the section writes the field under test");
    assert_eq!(section["host_group_opt_out"], true);
    validate_operation_result(ResourceOperation::SidebarGet, &snapshot(vec![section], vec![]))
        .unwrap_or_else(|error| panic!("sidebar.get result refused: {error:?}"));
}

#[test]
fn every_field_an_item_writes_is_in_the_catalog() {
    let item = an_item_with_every_field();
    assert_eq!(item.id, workspace_item_id(&WorkspaceRef::new("mini", "ws_1")));
    let item = serde_json::to_value(item).unwrap();
    validate_operation_result(ResourceOperation::SidebarGet, &snapshot(vec![], vec![item]))
        .unwrap_or_else(|error| panic!("sidebar.get result refused: {error:?}"));
}

#[test]
fn a_key_the_catalog_does_not_list_is_still_refused() {
    let mut section = serde_json::to_value(a_section_with_every_field()).unwrap();
    section["not_in_the_catalog"] = json!(true);
    let error =
        validate_operation_result(ResourceOperation::SidebarGet, &snapshot(vec![section], vec![]))
            .expect_err("an unknown section key passes the catalog");
    assert_eq!(error.code, "operation.failed");
}
