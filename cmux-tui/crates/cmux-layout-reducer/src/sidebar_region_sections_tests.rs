//! Every branch of the app's `bands(room:)`, `appSections(in:room:)`,
//! `presenting(hidingItems:apps:)`, `SidebarRegionReorder.move` and
//! `frame(of:in:)`, and the op's wire.

use super::*;
use crate::sidebar_layout::{Item, ItemRef, Look};
use crate::sidebar_region_layout::{Row, RowKind};

fn section(id: &str, region: Region, content: Content, items: &[(&str, &str, &str)]) -> Section {
    let mut section = Section::new(id, region, Look::List, content);
    section.items = items
        .iter()
        .map(|(id, kind, value)| Item::new(id, ItemRef::new(kind, value), true))
        .collect();
    section
}

fn items(id: &str, region: Region, items: &[(&str, &str, &str)]) -> Section {
    section(id, region, Content::Items, items)
}

fn app_section(id: &str, region: Region, contribution: &str) -> Section {
    let mut section = section(id, region, Content::App, &[]);
    section.contribution = Some(contribution.into());
    section
}

fn in_room(mut section: Section, room: &str) -> Section {
    section.room = Some(room.into());
    section
}

fn ids(sections: &[Section]) -> Vec<&str> {
    sections.iter().map(|section| section.id.as_str()).collect()
}

fn item_ids(section: &Section) -> Vec<&str> {
    section.items.iter().map(|item| item.id.as_str()).collect()
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> Rect {
    Rect { x, y, width, height } // struct-literal-ok: a rect is its four numbers
}

fn row(kind: RowKind, frame: Rect) -> Row {
    Row { kind, frame }
}

fn header(section: &str, frame: Rect) -> Row {
    row(RowKind::Header { section: section.into() }, frame)
}

fn list_row(item: &str, section: &str, frame: Rect) -> Row {
    row(RowKind::Item { item: item.into(), section: section.into() }, frame)
}

fn layout(rows: Vec<Row>) -> RegionLayout {
    RegionLayout { rows, ..RegionLayout::default() }
}

#[test]
fn bands_split_at_the_workspaces_section_in_region_order() {
    let sections = vec![
        items("sec_bottom", Region::Bottom, &[]),
        items("sec_mid_a", Region::Middle, &[]),
        section("sec_ws", Region::Middle, Content::Workspaces, &[]),
        items("sec_top", Region::Top, &[]),
        items("sec_mid_b", Region::Middle, &[]),
        items("sec_new", Region::Other("side".into()), &[]),
    ];
    let (above, below) = bands(&sections, None);
    assert_eq!(ids(&above), ["sec_top", "sec_mid_a"]);
    assert_eq!(ids(&below), ["sec_mid_b", "sec_bottom"]);
}

#[test]
fn bands_without_a_workspaces_section_are_all_above() {
    let sections = vec![items("sec_b", Region::Bottom, &[]), items("sec_a", Region::Top, &[])];
    let (above, below) = bands(&sections, None);
    assert_eq!(ids(&above), ["sec_a", "sec_b"]);
    assert!(below.is_empty());
}

#[test]
fn bands_with_the_workspaces_section_last_leave_nothing_below() {
    let sections = vec![
        items("sec_a", Region::Top, &[]),
        section("sec_ws", Region::Bottom, Content::Workspaces, &[]),
    ];
    let (above, below) = bands(&sections, None);
    assert_eq!(ids(&above), ["sec_a"]);
    assert!(below.is_empty());
}

#[test]
fn bands_show_a_room_section_only_in_its_room() {
    let sections = vec![
        in_room(items("sec_work", Region::Top, &[]), "work"),
        items("sec_all", Region::Top, &[]),
    ];
    assert_eq!(ids(&bands(&sections, None).0), ["sec_all"]);
    assert_eq!(ids(&bands(&sections, Some("work")).0), ["sec_work", "sec_all"]);
    assert_eq!(ids(&bands(&sections, Some("other")).0), ["sec_all"]);
}

#[test]
fn app_sections_keep_one_regions_app_sections_in_the_room() {
    let sections = vec![
        app_section("sec_b1", Region::Bottom, "a#one"),
        items("sec_items", Region::Bottom, &[]),
        app_section("sec_t", Region::Top, "b#two"),
        in_room(app_section("sec_b2", Region::Bottom, "c#three"), "work"),
    ];
    assert_eq!(ids(&app_sections(&sections, &Region::Bottom, None)), ["sec_b1"]);
    assert_eq!(ids(&app_sections(&sections, &Region::Bottom, Some("work"))), ["sec_b1", "sec_b2"]);
    assert_eq!(ids(&app_sections(&sections, &Region::Top, None)), ["sec_t"]);
}

#[test]
fn presenting_nothing_hidden_returns_the_sections_unchanged() {
    let sections = vec![items("sec_a", Region::Top, &[("itm_a", "app", "x")])];
    assert_eq!(presenting(&sections, &[], &[]), sections);
}

#[test]
fn presenting_drops_hidden_items_and_keeps_their_sections() {
    let sections = vec![items(
        "sec_a",
        Region::Top,
        &[("itm_a", "workspace", "s:ws_1"), ("itm_b", "workspace", "s:ws_2")],
    )];
    let shown = presenting(&sections, &["itm_a".into()], &[]);
    assert_eq!(ids(&shown), ["sec_a"]);
    assert_eq!(item_ids(&shown[0]), ["itm_b"]);
}

#[test]
fn presenting_drops_a_suppressed_apps_sections_and_items() {
    let sections = vec![
        app_section("sec_x", Region::Bottom, "x#feed"),
        app_section("sec_y", Region::Bottom, "y#feed"),
        // No `#`, or nothing before it: no owning app, so it stays.
        app_section("sec_plain", Region::Bottom, "x"),
        app_section("sec_empty_owner", Region::Bottom, "#x"),
        items(
            "sec_items",
            Region::Top,
            &[("itm_x", "app", "x"), ("itm_y", "app", "y"), ("itm_ws", "workspace", "x")],
        ),
    ];
    let shown = presenting(&sections, &[], &["x".into()]);
    assert_eq!(ids(&shown), ["sec_y", "sec_plain", "sec_empty_owner", "sec_items"]);
    assert_eq!(item_ids(&shown[3]), ["itm_y", "itm_ws"]);
}

#[test]
fn an_items_section_is_never_an_apps_section() {
    let mut section = items("sec_a", Region::Top, &[]);
    section.contribution = Some("x#feed".into());
    assert_eq!(ids(&presenting(&[section], &[], &["x".into()])), ["sec_a"]);
}

#[test]
fn frame_is_the_union_of_a_sections_rows() {
    let layout = layout(vec![
        header("sec_a", rect(0.0, 0.0, 100.0, 20.0)),
        list_row("itm_1", "sec_a", rect(10.0, 20.0, 80.0, 28.0)),
        row(
            RowKind::Tile { item: "itm_2".into(), section: "sec_a".into() },
            rect(0.0, 48.0, 120.0, 10.0),
        ),
        list_row("itm_3", "sec_b", rect(0.0, 100.0, 100.0, 28.0)),
    ]);
    assert_eq!(section_frame("sec_a", &layout), Some(rect(0.0, 0.0, 120.0, 58.0)));
    assert_eq!(section_frame("sec_b", &layout), Some(rect(0.0, 100.0, 100.0, 28.0)));
    assert_eq!(section_frame("sec_none", &layout), None);
}

fn two_sections() -> (Vec<Section>, RegionLayout) {
    let sections = vec![
        items(
            "sec_a",
            Region::Top,
            &[("itm_1", "workspace", "s:1"), ("itm_2", "workspace", "s:2")],
        ),
        items("sec_b", Region::Top, &[("itm_3", "workspace", "s:3")]),
        section("sec_app", Region::Top, Content::App, &[]),
    ];
    let layout = layout(vec![
        header("sec_a", rect(0.0, 0.0, 100.0, 20.0)),
        list_row("itm_1", "sec_a", rect(0.0, 20.0, 100.0, 20.0)),
        list_row("itm_2", "sec_a", rect(0.0, 40.0, 100.0, 20.0)),
        header("sec_b", rect(0.0, 60.0, 100.0, 20.0)),
        list_row("itm_3", "sec_b", rect(0.0, 80.0, 100.0, 20.0)),
        // A second header row stands in for sec_b's empty part below its last row.
        header("sec_b", rect(0.0, 100.0, 100.0, 20.0)),
        row(RowKind::App { section: "sec_app".into() }, rect(0.0, 120.0, 100.0, 40.0)),
    ]);
    (sections, layout)
}

fn moved(subject: Subject, y: f64) -> Option<Vec<Section>> {
    let (sections, layout) = two_sections();
    move_subject(&subject, 50.0, y, &layout, &sections)
}

#[test]
fn an_item_takes_the_place_of_the_item_under_the_pointer() {
    let out = moved(Subject::Item("itm_1".into()), 45.0).unwrap();
    assert_eq!(item_ids(&out[0]), ["itm_2", "itm_1"]);
    let out = moved(Subject::Item("itm_2".into()), 25.0).unwrap();
    assert_eq!(item_ids(&out[0]), ["itm_2", "itm_1"]);
}

#[test]
fn an_item_over_its_own_slot_moves_nothing() {
    assert_eq!(moved(Subject::Item("itm_1".into()), 25.0), None);
}

#[test]
fn an_item_moves_into_another_section_before_the_item_under_the_pointer() {
    let out = moved(Subject::Item("itm_1".into()), 85.0).unwrap();
    assert_eq!(item_ids(&out[0]), ["itm_2"]);
    assert_eq!(item_ids(&out[1]), ["itm_1", "itm_3"]);
}

#[test]
fn an_item_over_a_section_that_shows_its_reference_moves_nothing() {
    let (mut sections, layout) = two_sections();
    sections[1].items[0].reference = ItemRef::new("workspace", "s:1");
    assert_eq!(move_subject(&Subject::Item("itm_1".into()), 50.0, 85.0, &layout, &sections), None);
    // Over the same section's empty part: also refused.
    assert_eq!(move_subject(&Subject::Item("itm_1".into()), 50.0, 105.0, &layout, &sections), None);
}

#[test]
fn the_same_reference_in_its_own_section_still_moves() {
    let (mut sections, layout) = two_sections();
    sections[0].items[1].reference = ItemRef::new("workspace", "s:1");
    let out = move_subject(&Subject::Item("itm_1".into()), 50.0, 45.0, &layout, &sections).unwrap();
    assert_eq!(item_ids(&out[0]), ["itm_2", "itm_1"]);
}

#[test]
fn an_item_over_a_row_of_an_unknown_section_or_item_moves_nothing() {
    let (sections, mut layout) = two_sections();
    layout.rows.insert(0, list_row("itm_ghost", "sec_a", rect(0.0, 200.0, 100.0, 20.0)));
    layout.rows.insert(0, list_row("itm_3", "sec_gone", rect(0.0, 220.0, 100.0, 20.0)));
    let subject = Subject::Item("itm_1".into());
    assert_eq!(move_subject(&subject, 50.0, 205.0, &layout, &sections), None);
    assert_eq!(move_subject(&subject, 50.0, 225.0, &layout, &sections), None);
}

#[test]
fn an_item_over_a_header_or_empty_part_of_another_section_goes_last() {
    let out = moved(Subject::Item("itm_1".into()), 65.0).unwrap();
    assert_eq!(item_ids(&out[1]), ["itm_3", "itm_1"]);
    let out = moved(Subject::Item("itm_1".into()), 110.0).unwrap();
    assert_eq!(item_ids(&out[1]), ["itm_3", "itm_1"]);
}

#[test]
fn an_item_over_its_own_sections_header_moves_nothing() {
    assert_eq!(moved(Subject::Item("itm_1".into()), 5.0), None);
}

#[test]
fn an_item_over_an_app_section_or_nothing_moves_nothing() {
    assert_eq!(moved(Subject::Item("itm_1".into()), 130.0), None);
    assert_eq!(moved(Subject::Item("itm_1".into()), 500.0), None);
}

#[test]
fn an_unknown_item_moves_nothing() {
    assert_eq!(moved(Subject::Item("itm_none".into()), 85.0), None);
}

#[test]
fn a_section_takes_the_place_of_the_section_under_the_pointer() {
    let out = moved(Subject::Section("sec_a".into()), 85.0).unwrap();
    assert_eq!(ids(&out), ["sec_b", "sec_a", "sec_app"]);
    let out = moved(Subject::Section("sec_app".into()), 5.0).unwrap();
    assert_eq!(ids(&out), ["sec_app", "sec_a", "sec_b"]);
}

#[test]
fn a_section_over_itself_another_region_or_nothing_moves_nothing() {
    assert_eq!(moved(Subject::Section("sec_a".into()), 25.0), None);
    assert_eq!(moved(Subject::Section("sec_a".into()), 500.0), None);
    assert_eq!(moved(Subject::Section("sec_none".into()), 85.0), None);
    let (mut sections, layout) = two_sections();
    sections[1].region = Region::Bottom;
    assert_eq!(
        move_subject(&Subject::Section("sec_a".into()), 50.0, 85.0, &layout, &sections),
        None
    );
}

#[test]
fn the_op_answers_each_rule() {
    let sections = serde_json::json!([
        {"id": "sec_top", "region": "top", "look": "built_in", "content": "items",
         "items": [{"id": "itm_a", "ref": {"kind": "app", "value": "x"}}]},
        {"id": "sec_ws", "region": "middle", "look": "list", "content": "workspaces"},
        {"id": "sec_app", "region": "bottom", "look": "list", "content": "app", "contribution": "x#feed"}
    ]);
    let ask = |request: serde_json::Value| {
        let request: Request = serde_json::from_value(request).unwrap();
        serde_json::to_value(respond(&request)).unwrap()
    };
    let reply = ask(serde_json::json!({"rule": "bands", "sections": sections}));
    assert_eq!(reply["sections"][0]["id"], "sec_top");
    assert_eq!(reply["below"][0]["id"], "sec_app");
    let reply =
        ask(serde_json::json!({"rule": "app_sections", "sections": sections, "region": "bottom"}));
    assert_eq!(reply["sections"].as_array().unwrap().len(), 1);
    assert!(reply.get("below").is_none());
    let reply = ask(serde_json::json!({"rule": "presenting", "sections": sections, "apps": ["x"]}));
    assert_eq!(reply["sections"].as_array().unwrap().len(), 2);
    assert_eq!(reply["sections"][0]["items"], serde_json::json!([]));
    let layout = serde_json::json!({"rows": [
        {"kind": "header", "section": "sec_top", "frame": {"x": 0, "y": 0, "width": 10, "height": 10}}
    ], "cards": [], "tiled_cards": [], "card_sections": [], "separators": [], "separator_keys": [],
       "section_frames": [], "section_ids": [], "height": 10, "capped_height": 10});
    let reply = ask(serde_json::json!({"rule": "frame", "section": "sec_top", "layout": layout}));
    assert_eq!(reply["frame"]["width"], 10.0);
    let reply =
        ask(serde_json::json!({"rule": "move", "subject": {"section": "sec_app"}, "x": 1, "y": 1,
                                       "layout": layout, "sections": sections}));
    assert_eq!(reply, serde_json::json!({}));
}
