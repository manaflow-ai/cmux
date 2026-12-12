use super::*;

fn row(kind: RowKind, y: f64, group: Option<&str>, index: i64) -> Row {
    Row {
        kind,
        y,
        height: 20.0,
        section: "pinned".into(),
        group: group.map(String::from),
        sibling_index: index,
        ..Row::default()
    }
}

fn group_row(id: &str, y: f64, index: i64) -> Row {
    Row { key_group: Some(id.into()), ..row(RowKind::Group, y, Some(id), index) }
}

/// A section header, a loose row, a group of three and two loose rows, 6 pt
/// apart. Blocks: 0..20, 26..46, 52..118, 124..144, 150..170.
fn base() -> Vec<Row> {
    vec![
        row(RowKind::Section, 0.0, None, 0),
        row(RowKind::Workspace, 26.0, None, 0),
        group_row("g", 52.0, 1),
        row(RowKind::Workspace, 74.0, Some("g"), 0),
        row(RowKind::Workspace, 98.0, Some("g"), 0),
        row(RowKind::Workspace, 124.0, None, 2),
        row(RowKind::Workspace, 150.0, None, 3),
    ]
}

fn plan(allowed: Option<Vec<bool>>) -> Plan {
    Plan::new(blocks_of(&base()), 52.0, 60.0, 6.0, 6.0, allowed)
}

fn new_workspace(index: i64) -> Option<Drop> {
    Some(Drop::NewWorkspace { section: "pinned".into(), group: None, index })
}

fn ranges(blocks: &[Block]) -> Vec<(f64, f64)> {
    blocks.iter().map(|b| (b.range.lower, b.range.upper)).collect()
}

#[test]
fn a_group_from_another_window_uses_the_pointer_slot_across_whole_blocks() {
    let blocks = blocks_of(&base());
    for (y, index) in [(26.0, 0), (46.0, 1), (74.0, 1), (98.0, 2), (124.0, 2), (170.0, 4)] {
        assert_eq!(external_drop(y, &blocks), new_workspace(index), "y {y}");
    }
}

#[test]
fn an_empty_list_takes_no_external_drop() {
    assert_eq!(external_drop(10.0, &[]), None);
}

#[test]
fn an_empty_section_is_the_first_slot() {
    let rows = vec![row(RowKind::EmptySection, 0.0, None, 7)];
    assert_eq!(external_drop(50.0, &blocks_of(&rows)), new_workspace(0));
}

#[test]
fn above_the_first_loose_block_takes_its_own_index() {
    let rows = vec![row(RowKind::Workspace, 0.0, None, 4), row(RowKind::Workspace, 26.0, None, 5)];
    assert_eq!(external_drop(-5.0, &blocks_of(&rows)), new_workspace(4));
}

#[test]
fn the_blocks_are_the_top_level_things() {
    let plan = plan(None);
    assert_eq!(
        ranges(&plan.blocks),
        [(0.0, 20.0), (26.0, 46.0), (52.0, 118.0), (124.0, 144.0), (150.0, 170.0)]
    );
    let kinds: Vec<_> = plan.blocks.iter().map(|b| b.head.kind).collect();
    assert_eq!(
        kinds,
        [
            RowKind::Section,
            RowKind::Workspace,
            RowKind::Group,
            RowKind::Workspace,
            RowKind::Workspace
        ]
    );
    assert_eq!(plan.blocks[2].head.key_group.as_deref(), Some("g"));
}

#[test]
fn blocks_keep_members_with_their_head() {
    let rows = vec![
        row(RowKind::Section, 0.0, None, 0),
        row(RowKind::Workspace, 20.0, None, 0),
        group_row("g", 60.0, 1),
        row(RowKind::Workspace, 80.0, Some("g"), 0),
        row(RowKind::Workspace, 120.0, None, 2),
    ];
    assert_eq!(
        ranges(&blocks_of(&rows)),
        [(0.0, 20.0), (20.0, 40.0), (60.0, 100.0), (120.0, 140.0)]
    );
}

#[test]
fn a_subgroup_joins_its_parents_block_and_moves_the_next_index() {
    let mut sub = group_row("s", 100.0, 3);
    sub.depth = 1;
    sub.group = Some("g".into());
    let rows = vec![
        group_row("g", 60.0, 1),
        row(RowKind::Workspace, 80.0, Some("g"), 0),
        sub,
        row(RowKind::Workspace, 160.0, None, 4),
    ];
    let blocks = blocks_of(&rows);
    assert_eq!(ranges(&blocks), [(60.0, 120.0), (160.0, 180.0)]);
    assert_eq!(blocks[0].next_index, 4);
}

#[test]
fn rows_without_height_open_no_block() {
    let mut closing = row(RowKind::Workspace, 40.0, None, 1);
    closing.height = 0.0;
    let rows = vec![row(RowKind::Workspace, 0.0, None, 0), closing];
    assert_eq!(blocks_of(&rows).len(), 1);
}

#[test]
fn a_standing_header_starts_the_block_in_place_of_its_row() {
    let header = group_row("solo", 10.0, 2);
    let mut only = row(RowKind::Workspace, 12.0, Some("solo"), 0);
    only.standing_header = Some(Box::new(header));
    let blocks = blocks_of(&[only]);
    assert_eq!(blocks[0].head.kind, RowKind::Group);
    assert_eq!(blocks[0].range.lower, 10.0);
}

#[test]
fn a_loose_row_after_a_group_does_not_join_it() {
    let rows = vec![group_row("g", 0.0, 0), row(RowKind::Workspace, 30.0, None, 1)];
    assert_eq!(blocks_of(&rows).len(), 2);
}

#[test]
fn the_slot_at_lift_is_the_origin() {
    let plan = plan(None);
    assert_eq!(plan.origin, 2);
    assert_eq!(plan.slot(52.0 + 30.0), 2);
}

#[test]
fn each_blocks_middle_is_the_boundary() {
    let plan = plan(None);
    for index in 0..5 {
        let block = plan.blocks[index].range;
        let mid = (block.lower + block.upper) / 2.0;
        assert_eq!(plan.slot(mid - 0.01 + 30.0), index);
        assert_eq!(plan.slot(mid + 0.01 + 30.0), index + 1);
    }
}

#[test]
fn the_slot_is_a_step_function_of_the_pointer_alone() {
    let plan = plan(None);
    let mut last = 0;
    let mut seen = Vec::new();
    for step in -100..=500 {
        let y = f64::from(step) * 0.5;
        let slot = plan.slot(y);
        assert!(slot >= last, "slot {slot} at {y} after {last}");
        last = slot;
        seen.push(slot);
    }
    for (offset, expected) in seen.iter().enumerate().rev() {
        let y = (offset as f64 - 100.0) * 0.5;
        assert_eq!(plan.slot(y), *expected);
    }
    assert_eq!(plan.slot(-1000.0), 0);
    assert_eq!(plan.slot(1000.0), 5);
}

#[test]
fn a_refused_slot_gives_the_nearest_accepted() {
    let plan = plan(Some(vec![false, true, false, false, true, false]));
    assert_eq!(plan.allowed, [false, true, true, false, true, false]);
    assert_eq!(plan.slot(-100.0), 1);
    let block = plan.blocks[2].range;
    let mid3 = (block.lower + block.upper) / 2.0;
    assert_eq!(plan.slot(mid3 + 1.0 + 30.0), 2);
    assert_eq!(plan.slot(1000.0), 4);
}

#[test]
fn an_allowed_list_of_the_wrong_length_accepts_only_the_origin() {
    let plan = plan(Some(vec![true, true]));
    assert_eq!(plan.allowed, [false, false, true, false, false, false]);
    assert_eq!(plan.slot(-100.0), 2);
    assert_eq!(plan.slot(1000.0), 2);
}

#[test]
fn a_tall_groups_card_is_its_header_and_three_rows() {
    let r = |lower, upper| Range { lower, upper };
    let rows = [
        r(100.0, 128.0),
        r(130.0, 158.0),
        r(160.0, 188.0),
        r(190.0, 218.0),
        r(220.0, 248.0),
        r(250.0, 278.0),
    ];
    assert_eq!(card_height(&rows, 100.0, 178.0, MAX_CARD_ROWS), 118.0);
    assert_eq!(card_height(&rows[..4], 100.0, 118.0, MAX_CARD_ROWS), 118.0);
    assert_eq!(card_height(&rows[..1], 100.0, 28.0, MAX_CARD_ROWS), 28.0);
    let with_empty =
        [r(100.0, 128.0), r(128.0, 128.0), r(130.0, 158.0), r(160.0, 188.0), r(190.0, 218.0)];
    assert_eq!(card_height(&with_empty, 100.0, 118.0, MAX_CARD_ROWS), 118.0);
}

#[test]
fn the_cut_never_exceeds_the_full_height() {
    let r = |lower, upper| Range { lower, upper };
    let rows = [r(0.0, 10.0), r(10.0, 20.0), r(20.0, 30.0), r(30.0, 40.0), r(40.0, 90.0)];
    assert_eq!(card_height(&rows, 0.0, 35.0, MAX_CARD_ROWS), 35.0);
}

#[test]
fn the_gap_is_the_cards_height_and_the_spacing_below() {
    assert_eq!(plan(None).gap(), 66.0);
}

#[test]
fn the_slots_top_is_where_the_card_lands() {
    let plan = plan(None);
    let tops: Vec<f64> = (0..5).map(|s| plan.top_of(s)).collect();
    assert_eq!(tops, [0.0, 26.0, 52.0, 124.0, 150.0]);
    assert_eq!(plan.top_of(5), 176.0);
}

#[test]
fn past_no_blocks_the_card_lands_at_the_group_top() {
    let plan = Plan::new(Vec::new(), 12.0, 40.0, 6.0, 6.0, None);
    assert_eq!(plan.origin, 0);
    assert_eq!(plan.top_of(0), 12.0);
    assert_eq!(plan.slot(500.0), 0);
}
