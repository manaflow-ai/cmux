//! What the rail's pin key and menu read as pinned (plans/cmux-next/pinning-DESIGN.md rule 3).

use serde_json::json;

use super::*;

fn workspace(id: &str, section: &str, parent: Option<&str>, pinned: Option<bool>) -> Value {
    let mut item = json!({
        "id": format!("itm_{id}"),
        "section": section,
        "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": id}},
    });
    if let Some(parent) = parent {
        item["parent"] = json!(parent);
    }
    if let Some(pinned) = pinned {
        item["extra"] = json!({"pinned": pinned});
    }
    item
}

fn group(id: &str, section: &str) -> Value {
    json!({"id": id, "section": section, "order": "b", "body": {"type": "group", "name": id}})
}

fn model() -> SidebarDocModel {
    let mut model = SidebarDocModel::default();
    let loaded = model
        .load(&json!({
            "revision": "1",
            "sections": [
                {"id": PINNED_SECTION_ID, "region": "top", "order": "a"},
                {"id": "sec_m_s1", "order": "b"},
            ],
            "items": [
                workspace("band", PINNED_SECTION_ID, None, None),
                group("g_band", PINNED_SECTION_ID),
                workspace("band_member", PINNED_SECTION_ID, Some("g_band"), None),
                workspace("band_member_pinned", PINNED_SECTION_ID, Some("g_band"), Some(true)),
                group("g_list", "sec_m_s1"),
                workspace("member", "sec_m_s1", Some("g_list"), None),
                workspace("member_pinned", "sec_m_s1", Some("g_list"), Some(true)),
                workspace("member_unmarked", "sec_m_s1", Some("g_list"), Some(false)),
                workspace("loose", "sec_m_s1", None, None),
                workspace("loose_stale_mark", "sec_m_s1", None, Some(true)),
            ],
        }))
        .unwrap();
    assert!(loaded);
    model
}

fn pinned(model: &SidebarDocModel, workspace: &str) -> bool {
    model.workspace_item(workspace).unwrap().pinned()
}

#[test]
fn a_row_of_pinned_and_a_member_pinned_in_its_group_read_pinned() {
    let model = model();
    assert!(pinned(&model, "band"));
    assert!(pinned(&model, "member_pinned"), "a member pinned in a list group reads pinned");
    assert!(pinned(&model, "band_member_pinned"), "and so does one pinned in a pinned group");
}

#[test]
fn a_plain_member_and_a_loose_row_read_unpinned() {
    let model = model();
    assert!(!pinned(&model, "member"));
    assert!(!pinned(&model, "member_unmarked"));
    assert!(
        !pinned(&model, "band_member"),
        "a plain member of a pinned group is not pinned itself"
    );
    assert!(!pinned(&model, "loose"));
    assert!(!pinned(&model, "loose_stale_mark"), "a mark on a row with no group is not a pin");
}

#[test]
fn a_batch_that_pins_a_member_is_read_at_once() {
    let mut model = model();
    let outcome = model.apply_batch(&[
        json!({"kind": "state_upsert", "resource": "sidebar_item", "id": "itm_member",
               "value": workspace("member", "sec_m_s1", Some("g_list"), Some(true))}),
        json!({"kind": "state_upsert", "resource": "sidebar_doc", "id": "doc",
               "value": {"revision": "2", "previous_revision": "1"}}),
    ]);
    assert_eq!(outcome, BatchOutcome::Changed);
    assert!(pinned(&model, "member"));
}
