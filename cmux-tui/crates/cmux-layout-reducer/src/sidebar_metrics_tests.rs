//! Parity with the Swift: `SidebarRailTests` (layout, compression, hit test, mark state), and the
//! `SidebarColumns` and `SidebarLayoutMetrics` numbers the grid alignment tests read, each worked
//! out by hand from the Swift.

use super::*;

fn mark(id: &str, selected: bool) -> RailMark {
    RailMark { target: id.into(), is_selected: selected, state: RailState::Idle }
}

// MARK: Rail (SidebarRailTests)

#[test]
fn ticks_follow_sidebar_order_with_a_gap_between_groups() {
    let layout = RailLayout::new(
        &[vec![mark("a", false), mark("b", true)], vec![], vec![mark("c", false)]],
        40.0,
        600.0,
        &RailMetrics::default(),
    );
    assert_eq!(layout.scale, 1.0);
    let targets: Vec<&str> = layout.ticks.iter().map(|t| t.mark.target.as_str()).collect();
    assert_eq!(targets, ["a", "b", "c"]);
    let ys: Vec<f64> = layout.ticks.iter().map(|t| t.rect.y).collect();
    assert_eq!(ys, [42.0, 48.0, 62.0]);
    assert_eq!(ys[1] - ys[0], 6.0);
    // The empty group adds no gap: one group gap (8) plus the pitch.
    assert_eq!(ys[2] - ys[1], 14.0);
    assert!(layout.ticks.iter().all(|t| t.rect.max_x() <= RailMetrics::default().rail_width));
    assert!(layout.ticks[1].rect.width > layout.ticks[0].rect.width, "the selected tick is longer");
    assert_eq!(layout.ticks.iter().map(|t| t.row_y).collect::<Vec<_>>(), [40.0, 46.0, 60.0]);
}

#[test]
fn too_many_marks_compress_into_the_rail_instead_of_scrolling() {
    let marks: Vec<RailMark> = (0..300).map(|i| mark(&format!("w{i}"), false)).collect();
    let layout = RailLayout::new(&[marks], 0.0, 600.0, &RailMetrics::default());
    assert_eq!(layout.ticks.len(), 300);
    assert!(layout.scale < 1.0);
    assert!(layout.ticks.last().map_or(f64::INFINITY, |t| t.rect.max_y()) <= 600.0);
    assert!(layout.ticks.iter().all(|t| t.rect.height >= 1.0));
    assert_eq!(layout.pitch, 2.0);
    assert_eq!(layout.ticks[10].rect, Rect::new(0.0, 20.0, 4.0, 1.0));
}

#[test]
fn a_click_near_a_tick_finds_it_and_far_from_any_finds_nothing() {
    let layout = RailLayout::new(
        &[vec![mark("a", false), mark("b", false)]],
        10.0,
        400.0,
        &RailMetrics::default(),
    );
    let b = &layout.ticks[1];
    assert_eq!(layout.tick_near(b.rect.mid_y() + 2.0), Some(1));
    assert_eq!(layout.tick_near(300.0), None);
    // Halfway between two ticks, the first wins (`min(by:)`).
    assert_eq!(layout.tick_near(16.0), Some(0));
    assert_eq!(layout.row(b, 6.0), Rect::new(0.0, 16.0, 6.0, 6.0));
}

#[test]
fn no_marks_or_no_room_lay_out_nothing() {
    let none = RailLayout::new(&[vec![], vec![]], 0.0, 600.0, &RailMetrics::default());
    assert!(none.ticks.is_empty());
    assert_eq!((none.scale, none.pitch), (1.0, 0.0));
    let shut = RailLayout::new(&[vec![mark("a", false)]], 0.0, 0.0, &RailMetrics::default());
    assert!(shut.ticks.is_empty());
    assert_eq!(shut.tick_near(0.0), None);
}

#[test]
fn a_lone_tick_reaches_four_points() {
    let one = RailLayout::new(&[vec![mark("a", false)]], 0.0, 600.0, &RailMetrics::default());
    // mid 3; reach max(3, 6 / 2 + 1) = 4.
    assert_eq!(one.tick_near(7.0), Some(0));
    assert_eq!(one.tick_near(7.5), None);
}

#[test]
fn a_workspace_mark_shows_unread_before_working() {
    assert_eq!(RailState::of_workspace(false, true, false), RailState::Working);
    assert_eq!(RailState::of_workspace(false, false, true), RailState::Working);
    assert_eq!(RailState::of_workspace(true, true, false), RailState::Unread);
    assert_eq!(RailState::of_workspace(false, false, false), RailState::Idle);
    assert!(RailState::Unread > RailState::Working && RailState::Working > RailState::Idle);
}

// MARK: Columns

#[test]
fn compact_columns_sit_on_the_grid() {
    let c = Columns::new(200.0, false);
    assert_eq!((c.icon_box(), c.lead(), c.text()), (16.0, 8.0, 32.0));
    assert_eq!(c.text_with(false), 8.0, "a text-only row starts on lead");
    assert_eq!(c.trailing_center(0), 184.0);
    assert_eq!(c.trailing_center(1), 164.0);
    assert_eq!(c.trailing_edge(), 192.0);
    assert_eq!(c.text_end(0), 192.0);
    assert_eq!(c.text_end(1), 172.0);
    assert_eq!(c.text_end(2), 152.0);
    assert_eq!(c.icon_frame(28.0), Rect::new(8.0, 6.0, 16.0, 16.0));
    assert_eq!(c.disclosure_frame(28.0), Rect::new(-8.0, 6.0, 16.0, 16.0));
    assert_eq!(c.trailing_frame(1, 14.0, 10.0), Rect::new(159.0, 9.0, 10.0, 10.0));
    assert_eq!(Columns::text_origin_y(14.0, 10.0, 8.0), 8.0);
}

#[test]
fn comfortable_depth_and_overrides_move_the_columns() {
    let mut c = Columns::new(200.0, true);
    assert_eq!(c.icon_box(), 20.0);
    c.depth = 2;
    c.leading_offset = 3.0;
    assert_eq!(c.lead(), 43.0);
    c.depth = -1;
    assert_eq!(c.lead(), 11.0, "a negative depth counts as none");
    c.min_icon_box = 24.0;
    assert_eq!(c.icon_box(), 24.0);
    c.icon_box_override = Some(18.0);
    assert_eq!(c.icon_box(), 18.0, "the tuner's width wins over the rule");
    c.min_trailing_center_inset = 22.0;
    assert_eq!(c.trailing_center(0), 178.0);
    c.min_trailing_center_inset = 10.0;
    assert_eq!(c.trailing_center(0), 184.0);
    assert_eq!(Columns::icon_box_for(false, 0.0, None), 16.0);
}

#[test]
fn marks_from_a_right_to_left_cursor_stay_on_their_columns() {
    let c = Columns::new(200.0, false);
    let first = c.trailing_frame_before(c.trailing_edge(), 10.0, 10.0, 10.0);
    assert_eq!(first, Rect::new(179.0, 5.0, 10.0, 10.0));
    let edge = c.trailing_edge_before(&first);
    assert_eq!(edge, 172.0);
    let second = c.trailing_frame_before(edge, 10.0, 10.0, 10.0);
    assert_eq!(second.mid_y(), 10.0);
    assert_eq!(second.x + 5.0, c.trailing_center(1));
}

#[test]
fn a_wide_badge_ends_on_its_slot_and_reserves_whole_pitches() {
    let c = Columns::new(200.0, false);
    let badge = c.trailing_frame_before(c.trailing_edge(), 10.0, 30.0, 12.0);
    assert_eq!(badge, Rect::new(162.0, 4.0, 30.0, 12.0));
    assert_eq!(c.trailing_edge_before(&badge), 152.0);
}

#[test]
fn a_fractional_pitch_never_skips_a_column() {
    // #44449: the control plus a tenth of it.
    let mut c = Columns::new(200.0, false);
    c.trailing_pitch = 17.6;
    let frame = c.trailing_frame(1, 10.0, 10.0);
    let edge = c.trailing_edge_before(&frame);
    assert!((edge - 156.8).abs() < 1e-9, "{edge}");
    let next = c.trailing_frame_before(edge, 10.0, 10.0, 10.0);
    assert!((next.x + 5.0 - c.trailing_center(2)).abs() < 1e-9);
}

// MARK: Row height (SidebarLayoutMetrics)

fn metrics() -> RowMetrics {
    RowMetrics {
        row_height: 28.0,
        row_height_with_subtitle: 44.0,
        two_line_rows: false,
        status_line_height: 14.0,
        progress_bar_height: 8.0,
        status_bottom_padding: 4.0,
    }
}

#[test]
fn a_row_takes_one_two_or_three_lines() {
    let m = metrics();
    assert_eq!(m.height(&RowLines::default()), 28.0);
    assert_eq!(m.height(&RowLines { detail: true, ..Default::default() }), 44.0);
    assert_eq!(m.height(&RowLines { detail: true, meta: true, ..Default::default() }), 60.0);
}

#[test]
fn an_expanded_row_never_drops_below_two_lines() {
    let m = RowMetrics { two_line_rows: true, ..metrics() };
    assert_eq!(m.row_step(), 44.0);
    assert_eq!(m.height(&RowLines::default()), 44.0);
    assert_eq!(m.height(&RowLines { meta: true, detail: true, ..Default::default() }), 60.0);
}

#[test]
fn a_status_block_adds_its_lines_bar_and_padding() {
    let m = metrics();
    let status = RowLines { status_lines: Some(2), progress: true, ..Default::default() };
    assert_eq!(m.status_height(&status), 40.0);
    assert_eq!(m.height(&status), 68.0);
    let bare = RowLines { status_lines: Some(1), ..Default::default() };
    assert_eq!(m.status_height(&bare), 18.0);
    let progress_only = RowLines { progress: true, ..Default::default() };
    assert_eq!(m.status_height(&progress_only), 0.0, "no status block, no bar slot");
}

// MARK: Wire

#[test]
fn the_op_answers_each_rule() {
    let req: Request = serde_json::from_str(
        r#"{"rule":"columns","columns":{"rowWidth":200,"comfortable":false},"query":"lines","height":28,"hasLeadingMark":true}"#,
    )
    .expect("columns");
    let Reply::Lines(lines) = respond(&req) else { panic!("lines") };
    assert_eq!((lines.lead, lines.text, lines.trailing_edge), (8.0, 32.0, 192.0));

    let req: Request = serde_json::from_str(
        r#"{"rule":"rail","groups":[[{"target":"a"},{"target":"b","isSelected":true}]],"top":10,"available":400,"near":[21,300]}"#,
    )
    .expect("rail");
    let reply = serde_json::to_value(respond(&req)).expect("reply");
    assert_eq!(reply["near"], serde_json::json!([1, null]));
    assert_eq!(reply["ticks"][1]["rect"]["width"], 6.0);
    assert_eq!(reply["rows"][0]["y"], 10.0);

    let req: Request = serde_json::from_str(
        r#"{"rule":"row_height","metrics":{"rowHeight":28,"rowHeightWithSubtitle":44},"rows":[{},{"detail":true,"statusLines":1}]}"#,
    )
    .expect("row_height");
    let reply = serde_json::to_value(respond(&req)).expect("reply");
    assert_eq!(reply["heights"], serde_json::json!([28.0, 62.0]));
}
