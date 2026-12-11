//! Parity with the Swift `SidebarGroupDragPlanTests` (CmuxNextAppTests): the same base, plan and
//! expectations, so the Swift view's answers through the FFI match the Swift it replaced.

use super::*;

fn row(kind: RowKind, y: f64, group: Option<&str>, index: i64) -> Row {
    Row {
        kind,
        group: group.map(str::to_owned),
        group_id: (kind == RowKind::Group).then(|| group.unwrap_or_default().to_owned()),
        depth: 0,
        y,
        height: 20.0,
        sibling_index: index,
    }
}

/// A section header, a loose row, a group of three and two loose rows, 6 pt apart.
/// Blocks: 0...20, 26...46, 52...118, 124...144, 150...170.
fn base() -> Vec<Row> {
    vec![
        row(RowKind::Section, 0.0, None, 0),
        row(RowKind::Workspace, 26.0, None, 0),
        row(RowKind::Group, 52.0, Some("g"), 1),
        row(RowKind::Workspace, 74.0, Some("g"), 0),
        row(RowKind::Workspace, 98.0, Some("g"), 0),
        row(RowKind::Workspace, 124.0, None, 2),
        row(RowKind::Workspace, 150.0, None, 3),
    ]
}

fn plan(allowed: Option<Vec<bool>>) -> Plan {
    Plan::new(blocks(&base()), 52.0, 60.0, 6.0, 6.0, allowed)
}

fn ranges(plan: &Plan) -> Vec<(f64, f64)> {
    plan.blocks.iter().map(|block| (block.low, block.high)).collect()
}

fn mid(plan: &Plan, index: usize) -> f64 {
    plan.blocks.get(index).map_or(f64::NAN, |block| (block.low + block.high) / 2.0)
}

#[test]
fn a_group_from_another_window_uses_the_pointer_slot_across_whole_blocks() {
    let blocks = blocks(&base());
    for (y, index) in [(26.0, 0), (46.0, 1), (74.0, 1), (98.0, 2), (124.0, 2), (170.0, 4)] {
        assert_eq!(external_drop(y, &blocks).map(|(_, index)| index), Some(index), "y {y}");
    }
    assert_eq!(external_drop(0.0, &[]), None);
}

/// A band cut into runs between its groups: each run is one block row, numbered with the node it stands before.
/// A group dropped under a run takes that node's place, not the one after it.
#[test]
fn a_group_dropped_under_a_block_of_items_takes_the_index_the_block_stands_before() {
    let rows = vec![
        row(RowKind::Block, 0.0, None, 0),
        row(RowKind::Group, 26.0, Some("g"), 0),
        row(RowKind::Workspace, 52.0, Some("g"), 0),
        row(RowKind::Block, 78.0, None, 1),
        row(RowKind::Group, 104.0, Some("h"), 1),
    ];
    let blocks = blocks(&rows);
    let next: Vec<i64> = blocks.iter().map(|block| block.next_index).collect();
    assert_eq!(next, vec![0, 1, 1, 2]);
    for (y, index) in [(0.0, 0), (20.0, 0), (72.0, 1), (98.0, 1), (124.0, 2)] {
        assert_eq!(external_drop(y, &blocks).map(|(_, index)| index), Some(index), "y {y}");
    }
    // Any other row that opens its own block is a node: the next index is the one after it.
    let other = blocks_of_one(RowKind::Other);
    assert_eq!(other, 4);
    let wire: RowKind = serde_json::from_str("\"block\"").unwrap_or_else(|error| panic!("{error}"));
    assert_eq!(wire, RowKind::Block);
}

/// The next index of a lone row of `kind` whose sibling index is 3.
fn blocks_of_one(kind: RowKind) -> i64 {
    blocks(&[row(kind, 0.0, None, 3)]).first().map_or(-1, |block| block.next_index)
}

#[test]
fn the_blocks_are_the_top_level_things() {
    let plan = plan(None);
    assert_eq!(
        ranges(&plan),
        vec![(0.0, 20.0), (26.0, 46.0), (52.0, 118.0), (124.0, 144.0), (150.0, 170.0)]
    );
    let heads: Vec<usize> = plan.blocks.iter().map(|block| block.head).collect();
    assert_eq!(heads, vec![0, 1, 2, 5, 6]);
}

#[test]
fn blocks_keep_members_with_their_head() {
    let rows = vec![
        row(RowKind::Section, 0.0, None, 0),
        row(RowKind::Workspace, 20.0, None, 0),
        row(RowKind::Group, 60.0, Some("g"), 0),
        row(RowKind::Workspace, 80.0, Some("g"), 0),
        row(RowKind::Workspace, 120.0, None, 0),
    ];
    let got: Vec<(f64, f64)> = blocks(&rows).iter().map(|block| (block.low, block.high)).collect();
    assert_eq!(got, vec![(0.0, 20.0), (20.0, 40.0), (60.0, 100.0), (120.0, 140.0)]);
}

#[test]
fn subgroups_and_rows_of_no_height_join_or_skip() {
    let mut sub = row(RowKind::Group, 40.0, Some("s"), 4);
    sub.depth = 1;
    let mut empty = row(RowKind::Workspace, 70.0, None, 0);
    empty.height = 0.0;
    let rows = vec![
        row(RowKind::Group, 0.0, Some("g"), 1),
        sub,
        empty,
        row(RowKind::Workspace, 90.0, None, 2),
    ];
    let got = blocks(&rows);
    assert_eq!(got.len(), 2);
    assert_eq!(got.first().map(|block| (block.high, block.next_index)), Some((60.0, 5)));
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
        let mid = mid(&plan, index);
        assert_eq!(plan.slot(mid - 0.01 + 30.0), index);
        assert_eq!(plan.slot(mid + 0.01 + 30.0), index + 1);
    }
}

#[test]
fn the_slot_is_a_step_function_of_the_pointer_alone() {
    let plan = plan(None);
    let mut last = 0;
    let mut seen = Vec::new();
    for step in 0..=600 {
        let y = -50.0 + f64::from(step) * 0.5;
        let slot = plan.slot(y);
        assert!(slot >= last, "slot {slot} at {y} after {last}");
        last = slot;
        seen.push((y, slot));
    }
    for (y, slot) in seen.iter().rev() {
        assert_eq!(plan.slot(*y), *slot);
    }
    assert_eq!(plan.slot(-1000.0), 0);
    assert_eq!(plan.slot(1000.0), 5);
}

#[test]
fn a_refused_slot_gives_the_nearest_accepted() {
    let plan = plan(Some(vec![false, true, false, false, true, false]));
    assert_eq!(plan.allowed, vec![false, true, true, false, true, false]);
    assert_eq!(plan.slot(-100.0), 1);
    assert_eq!(plan.slot(mid(&plan, 2) + 1.0 + 30.0), 2);
    assert_eq!(plan.slot(1000.0), 4);
}

#[test]
fn allowed_of_the_wrong_length_allows_only_the_origin() {
    let plan = plan(Some(vec![true]));
    assert_eq!(plan.allowed, vec![false, false, true, false, false, false]);
    assert_eq!(plan.slot(1000.0), 2);
}

#[test]
fn a_tall_groups_card_is_its_header_and_three_rows() {
    let rows = [
        (100.0, 128.0),
        (130.0, 158.0),
        (160.0, 188.0),
        (190.0, 218.0),
        (220.0, 248.0),
        (250.0, 278.0),
    ];
    assert_eq!(card_height(&rows, 100.0, 178.0, 3), 118.0);
    assert_eq!(card_height(rows.get(..4).unwrap_or_default(), 100.0, 118.0, 3), 118.0);
    assert_eq!(card_height(&[(100.0, 128.0)], 100.0, 28.0, 3), 28.0);
    let with_empty =
        [(100.0, 128.0), (128.0, 128.0), (130.0, 158.0), (160.0, 188.0), (190.0, 218.0)];
    assert_eq!(card_height(&with_empty, 100.0, 118.0, 3), 118.0);
}

#[test]
fn the_gap_is_the_cards_height() {
    assert_eq!(plan(None).gap(), 66.0);
}

#[test]
fn the_slots_top_is_where_the_card_lands() {
    let plan = plan(None);
    let tops: Vec<f64> = (0..=5).map(|slot| plan.top_of(slot)).collect();
    assert_eq!(tops, vec![0.0, 26.0, 52.0, 124.0, 150.0, 176.0]);
    let empty = Plan::new(Vec::new(), 40.0, 10.0, 6.0, 6.0, None);
    assert_eq!(empty.top_of(0), 40.0);
}

#[test]
fn the_json_ops_answer_like_the_functions() {
    let request: Request = serde_json::from_value(json!({
        "op": "plan", "rows": base(), "group_top": 52.0, "card": 60.0, "lead": 6.0, "trail": 6.0
    }))
    .unwrap_or(Request::Blocks { rows: Vec::new() });
    let answer = respond(request);
    let plan_value = answer.get("plan").cloned().unwrap_or(Value::Null);
    assert_eq!(plan_value.get("origin"), Some(&json!(2)));
    let slot: Request =
        serde_json::from_value(json!({"op": "slot", "plan": plan_value, "centre": 1000.0}))
            .unwrap_or(Request::Blocks { rows: Vec::new() });
    assert_eq!(respond(slot), json!({"slot": 5, "top": 176.0}));
    let make: Request = serde_json::from_value(json!({
        "op": "make", "blocks": blocks(&base()), "group_top": 52.0, "card": 60.0, "lead": 6.0, "trail": 6.0,
        "allowed": [true]
    }))
    .unwrap_or(Request::Blocks { rows: Vec::new() });
    let made = respond(make);
    assert_eq!(
        made.pointer("/plan/allowed"),
        Some(&json!([false, false, true, false, false, false]))
    );
    let drop: Request =
        serde_json::from_value(json!({"op": "external_drop", "rows": base(), "y": 46.0}))
            .unwrap_or(Request::Blocks { rows: Vec::new() });
    assert_eq!(respond(drop), json!({"drop": {"head": 1, "index": 1}}));
    let held: Request = serde_json::from_value(
        json!({"op": "external_drop_blocks", "blocks": blocks(&base()), "y": 170.0}),
    )
    .unwrap_or(Request::Blocks { rows: Vec::new() });
    assert_eq!(respond(held), json!({"drop": {"head": 6, "index": 4}}));
    let height: Request = serde_json::from_value(
        json!({"op": "card_height", "rows": [[100.0, 128.0]], "top": 100.0, "full": 28.0}),
    )
    .unwrap_or(Request::Blocks { rows: Vec::new() });
    assert_eq!(respond(height), json!({"height": 28.0}));
    let unknown_kind: Row =
        serde_json::from_value(json!({"kind": "banner", "y": 0.0, "height": 1.0}))
            .unwrap_or_else(|_| row(RowKind::Item, 0.0, None, 0));
    assert_eq!(unknown_kind.kind, RowKind::Other);
}
