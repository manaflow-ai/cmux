//! Deterministic unit tests and property fuzzer for atomic split/close
//! equalization (`split-sizing-policy-v1`, `close-sizing-policy-v1`),
//! monotonic `layout_revision` fencing (`layout-revision-fence-v1`), and
//! `active_pane` TOCTOU safety (`CMUX-2278`, `CMUX-2281`).

use std::collections::{HashMap, HashSet};

use super::*;
use crate::model::Node;
use crate::{
    CloseSizingPolicy, STALE_LAYOUT_REVISION_CODE, SplitSizingPolicy, TabDropEdge,
    TerminalSpawnOptions, ZoomMode,
};

fn leaf_spans(node: &Node, axis: SplitDir) -> Vec<(PaneId, f64)> {
    fn walk(node: &Node, axis: SplitDir, scale: f64, out: &mut Vec<(PaneId, f64)>) {
        match node {
            Node::Leaf(pane) | Node::Stack { expanded: pane, .. } => out.push((*pane, scale)),
            Node::Split { dir, ratio, a, b, .. } => {
                let r = f64::from(*ratio);
                if *dir == axis {
                    walk(a, axis, scale * r, out);
                    walk(b, axis, scale * (1.0 - r), out);
                } else {
                    walk(a, axis, scale, out);
                    walk(b, axis, scale, out);
                }
            }
        }
    }
    let mut out = Vec::new();
    walk(node, axis, 1.0, &mut out);
    out
}

fn check_node_invariants(node: &Node) -> (f64, f64) {
    match node {
        Node::Leaf(_) | Node::Stack { .. } => (1.0, 1.0),
        Node::Split { dir, ratio, a, b, .. } => {
            assert!(ratio.is_finite(), "non-finite split ratio: {ratio}");
            assert!(
                (0.05..=0.95).contains(ratio),
                "split ratio {ratio} outside representable bounds [0.05, 0.95]"
            );
            let (wa, ha) = check_node_invariants(a);
            let (wb, hb) = check_node_invariants(b);
            let r = f64::from(*ratio);
            match dir {
                SplitDir::Right => (r * wa + (1.0 - r) * wb, ha.min(hb)),
                SplitDir::Down => (wa.min(wb), r * ha + (1.0 - r) * hb),
            }
        }
    }
}

fn assert_screen_invariants(mux: &Arc<Mux>, prev_revisions: &mut HashMap<ScreenId, u64>) {
    mux.with_state(|state| {
        for workspace in &state.workspaces {
            for screen in &workspace.screens {
                let prev = prev_revisions.entry(screen.id).or_insert(0);
                assert!(
                    screen.layout_revision >= *prev,
                    "screen {} layout_revision regressed from {} to {}",
                    screen.id,
                    *prev,
                    screen.layout_revision
                );
                *prev = screen.layout_revision;

                let (w_sum, h_sum) = check_node_invariants(&screen.root);
                assert!(
                    (w_sum - 1.0).abs() < 1e-3 && (h_sum - 1.0).abs() < 1e-3,
                    "tree span sums deviated from 1.0: ({w_sum}, {h_sum})"
                );

                let mut panes = Vec::new();
                screen.root.pane_ids(&mut panes);
                let unique: HashSet<PaneId> = panes.iter().copied().collect();
                assert_eq!(panes.len(), unique.len(), "duplicate pane in screen.root");
                assert!(!panes.is_empty(), "screen {} has zero panes", screen.id);
                for &pane in &panes {
                    assert!(
                        state.panes.contains_key(&pane),
                        "phantom pane {pane} in screen.root missing from state.panes"
                    );
                }
                assert!(
                    unique.contains(&screen.active_pane),
                    "active_pane {} missing from screen.root {:?}",
                    screen.active_pane,
                    panes
                );
                if let Some(zoomed) = screen.zoomed_pane {
                    assert!(
                        unique.contains(&zoomed),
                        "zoomed_pane {zoomed} missing from screen.root {:?}",
                        panes
                    );
                }
                if screen.layout_columns_active() {
                    for column in &screen.layout_columns {
                        assert!(
                            column.width.is_finite()
                                && (MIN_VIEWPORT_PANE_WIDTH..=MAX_VIEWPORT_PANE_WIDTH)
                                    .contains(&column.width),
                            "invalid column width {}",
                            column.width
                        );
                        let (cw, ch) = check_node_invariants(&column.root);
                        assert!(
                            (cw - 1.0).abs() < 1e-3 && (ch - 1.0).abs() < 1e-3,
                            "column {} tree span sums deviated from 1.0: ({cw}, {ch})",
                            column.id
                        );
                    }
                }
            }
        }
    });
}

fn split_with_policy(
    mux: &Arc<Mux>,
    target: PaneId,
    dir: SplitDir,
    before: bool,
    sizing: Option<SplitSizingPolicy>,
) -> PaneId {
    let mut options = TerminalSpawnOptions::default();
    options.sizing = sizing;
    let created = mux
        .split_placed_with_options_as(&Actor::local_user(), target, dir, before, options, None)
        .unwrap();
    mux.with_state(|state| state.pane_of(created.surface.id).unwrap())
}

fn first_screen_snapshot(mux: &Arc<Mux>) -> (ScreenId, Node, u64, Option<PaneId>, Vec<SplitId>) {
    mux.with_state(|state| {
        let screen = &state.workspaces[0].screens[0];
        let mut splits = Vec::new();
        collect_splits(&screen.root, &mut splits);
        (screen.id, screen.root.clone(), screen.layout_revision, screen.zoomed_pane, splits)
    })
}

fn collect_splits(node: &Node, out: &mut Vec<SplitId>) {
    if let Node::Split { id, a, b, .. } = node {
        out.push(*id);
        collect_splits(a, out);
        collect_splits(b, out);
    }
}

#[test]
fn atomic_even_split_equalizes_chain_in_single_revision_and_unzooms() {
    let mux = test_mux();
    let first = mux.new_workspace(None, Some((80, 22))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let (_, _, rev0, _, _) = first_screen_snapshot(&mux);

    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let (_, root1, rev1, _, _) = first_screen_snapshot(&mux);
    assert_eq!(rev1, rev0 + 1, "even split must commit in exactly one layout_revision bump");
    let spans2 = leaf_spans(&root1, SplitDir::Right);
    assert_eq!(spans2.len(), 2);
    for (_, span) in &spans2 {
        assert!((*span - 0.5).abs() < 1e-4, "expected 0.5, got {spans2:?}");
    }

    let p3 = split_with_policy(&mux, p2, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let (_, root2, rev2, _, _) = first_screen_snapshot(&mux);
    assert_eq!(rev2, rev1 + 1, "second even split must commit in one layout_revision bump");
    let spans3 = leaf_spans(&root2, SplitDir::Right);
    assert_eq!(spans3.len(), 3);
    for (_, span) in &spans3 {
        assert!((*span - 1.0 / 3.0).abs() < 1e-3, "expected 1/3 each, got {spans3:?}");
    }

    // Zoom p3, then split right with Even: must auto-unzoom and equalize all 4 panes to 1/4!
    mux.zoom_pane_as(&Actor::local_user(), Some(p3), ZoomMode::On).unwrap();
    let (_, _, rev_zoom, zoomed, _) = first_screen_snapshot(&mux);
    assert_eq!(zoomed, Some(p3));

    let _p4 = split_with_policy(&mux, p3, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let (_, root3, rev3, zoomed_after, _) = first_screen_snapshot(&mux);
    assert_eq!(zoomed_after, None, "split must auto-unzoom");
    assert_eq!(rev3, rev_zoom + 1, "even split from zoomed must commit in one revision bump");
    let spans4 = leaf_spans(&root3, SplitDir::Right);
    assert_eq!(spans4.len(), 4);
    for (_, span) in &spans4 {
        assert!((*span - 0.25).abs() < 1e-3, "expected 1/4 each, got {spans4:?}");
    }
}

#[test]
fn atomic_halve_split_preserves_existing_parent_ratio() {
    let mux = test_mux();
    let first = mux.new_workspace(None, Some((80, 22))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Halve));
    let _p3 = split_with_policy(&mux, p2, SplitDir::Right, false, Some(SplitSizingPolicy::Halve));
    let (_, root, _, _, _) = first_screen_snapshot(&mux);
    let spans = leaf_spans(&root, SplitDir::Right);
    assert_eq!(spans.len(), 3);
    assert!((spans[0].1 - 0.5).abs() < 1e-3, "halve keeps p1 at 0.5: {spans:?}");
    assert!((spans[1].1 - 0.25).abs() < 1e-3, "halve splits p2 to 0.25: {spans:?}");
    assert!((spans[2].1 - 0.25).abs() < 1e-3, "halve splits p3 to 0.25: {spans:?}");
}

#[test]
fn atomic_close_equalizes_unzoomed_and_zoomed_self_close_and_fits_columns() {
    let mux = test_mux();
    let first = mux.new_workspace(None, Some((80, 22))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let p3 = split_with_policy(&mux, p2, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let p4 = split_with_policy(&mux, p3, SplitDir::Right, false, Some(SplitSizingPolicy::Even));

    // Close p4 with even=true -> surviving 3 panes become exact [1/3, 1/3, 1/3] in one commit!
    let (_, _, rev_before, _, _) = first_screen_snapshot(&mux);
    let closed = mux
        .close_pane_with_sizing_as(
            &Actor::local_user(),
            p4,
            Some(CloseSizingPolicy { even: true, fit_columns: false }),
        )
        .unwrap();
    assert!(closed);
    let (_, root, rev_after, _, _) = first_screen_snapshot(&mux);
    assert_eq!(rev_after, rev_before + 1, "atomic close equalization is one revision bump");
    let spans = leaf_spans(&root, SplitDir::Right);
    assert_eq!(spans.len(), 3);
    for (_, span) in &spans {
        assert!((*span - 1.0 / 3.0).abs() < 1e-3, "expected 1/3 each after close, got {spans:?}");
    }

    // Zoom p3, then close p3 (the zoomed pane itself) -> unzooms AND equalizes p1, p2 to [0.5, 0.5]!
    mux.zoom_pane_as(&Actor::local_user(), Some(p3), ZoomMode::On).unwrap();
    let (_, _, rev_zoom, zoomed, _) = first_screen_snapshot(&mux);
    assert_eq!(zoomed, Some(p3));
    let closed = mux
        .close_pane_with_sizing_as(
            &Actor::local_user(),
            p3,
            Some(CloseSizingPolicy { even: true, fit_columns: false }),
        )
        .unwrap();
    assert!(closed);
    let (_, root_after_zoom_close, rev_after_zoom_close, zoomed_after, _) =
        first_screen_snapshot(&mux);
    assert_eq!(zoomed_after, None);
    assert_eq!(rev_after_zoom_close, rev_zoom + 1);
    let spans2 = leaf_spans(&root_after_zoom_close, SplitDir::Right);
    assert_eq!(spans2.len(), 2);
    for (_, span) in &spans2 {
        assert!(
            (*span - 0.5).abs() < 1e-3,
            "expected 0.5 each after zoomed-pane close: {spans2:?}"
        );
    }

    // Test fit_columns on scrolling columns.
    let mux_cols = test_mux();
    let s1 = mux_cols.new_workspace(None, Some((80, 22))).unwrap();
    let c1 = mux_cols.with_state(|state| state.pane_of(s1.id).unwrap());
    let s2 = mux_cols.new_pane_right(c1, 0.5, Some((40, 22))).unwrap();
    let c2 = mux_cols.with_state(|state| state.pane_of(s2.id).unwrap());
    let s3 = mux_cols.new_pane_right(c2, 0.33, Some((26, 22))).unwrap();
    let c3 = mux_cols.with_state(|state| state.pane_of(s3.id).unwrap());
    mux_cols
        .set_layout_sizes_in_transaction_checked_as(
            &Actor::local_user(),
            &[
                LayoutSizeValue::PaneWidth { pane: c1, width: 1.0 / 3.0 },
                LayoutSizeValue::PaneWidth { pane: c2, width: 1.0 / 3.0 },
                LayoutSizeValue::PaneWidth { pane: c3, width: 1.0 / 3.0 },
            ],
            1,
            1,
        )
        .unwrap();
    mux_cols
        .close_tabs_for_with_sizing(
            vec![s3.id],
            false,
            None,
            Some(CloseSizingPolicy { even: true, fit_columns: true }),
            &WorkspaceMutation::local("test", Actor::local_user()),
        )
        .unwrap();
    let widths: Vec<f32> = mux_cols.with_state(|state| {
        state.workspaces[0].screens[0].layout_columns.iter().map(|c| c.width).collect()
    });
    assert_eq!(widths.len(), 2);
    for width in &widths {
        assert!((width - 0.5).abs() < 1e-3, "expected fit_columns [0.5, 0.5], got {widths:?}");
    }
}

#[test]
fn atomic_close_equalization_preserves_pre_close_history_for_reopen() {
    let mux = test_mux();
    let s1 = mux.new_workspace(None, Some((80, 22))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(s1.id).unwrap());
    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let p3 = split_with_policy(&mux, p2, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let s3 = mux.with_state(|state| state.panes[&p3].tabs[0]);

    // Close p3 atomically with even=true -> p1, p2 immediately become [0.5, 0.5], while closed
    // history captures the pre-close [1/3, 1/3, 1/3] layout!
    mux.close_surface_with_sizing_as(
        &Actor::local_user(),
        s3,
        Some(CloseSizingPolicy { even: true, fit_columns: false }),
    )
    .unwrap();
    let (_, root_after_close, _, _, _) = first_screen_snapshot(&mux);
    let spans_after_close = leaf_spans(&root_after_close, SplitDir::Right);
    assert_eq!(spans_after_close.len(), 2);
    assert!((spans_after_close[0].1 - 0.5).abs() < 1e-3);

    // Reopen the closed tab: must refold back to [1/3, 1/3, 1/3]!
    let _reopened = mux
        .state_reopen_closed(
            &WorkspaceMutation::local("test", Actor::local_user()),
            None,
            &crate::state::closed_history::ReopenRequest::default(),
        )
        .unwrap();
    let (_, root_reopened, _, _, _) = first_screen_snapshot(&mux);
    let spans_reopened = leaf_spans(&root_reopened, SplitDir::Right);
    assert_eq!(spans_reopened.len(), 3);
    for (_, span) in &spans_reopened {
        assert!(
            (*span - 1.0 / 3.0).abs() < 2e-2,
            "reopen after atomic even close must restore [1/3, 1/3, 1/3], got {spans_reopened:?}"
        );
    }
}

#[test]
fn layout_revision_wire_and_fenced_writes_reject_stale_revisions() {
    let mux = test_mux();
    let first = mux.new_workspace(None, Some((80, 22))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let _p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));

    let (_, _, rev1, _, splits) = first_screen_snapshot(&mux);
    let split_id = splits[0];

    // Verify wire serialization exposes `layout_revision`.
    let layout_wire = mux.with_state(|state| {
        crate::tree_wire::screen_layout_json(
            &state.workspaces[0].screens[0],
            &state.resource_indexes.split_ids,
        )
    });
    assert_eq!(layout_wire["layout_revision"].as_u64(), Some(rev1));

    // Stale expected_layout_revision must be rejected with `stale-layout-revision` and mutate nothing.
    let stale_err = mux
        .set_split_ratio_checked_fenced_as(&Actor::local_user(), split_id, 0.3, Some(rev1 - 1))
        .unwrap_err();
    assert_eq!(stale_err.code(), STALE_LAYOUT_REVISION_CODE);
    assert!(matches!(
        stale_err,
        LayoutRatioError::StaleLayoutRevision { expected, current }
            if expected == rev1 - 1 && current == rev1
    ));

    // Stale batch `set-layout-sizes` must also reject even if value matches current ratio!
    let stale_batch = mux
        .set_layout_sizes_in_transaction_checked_fenced_as(
            &Actor::local_user(),
            &[LayoutSizeValue::SplitRatio { split: split_id, ratio: 0.5 }],
            7,
            1,
            Some(rev1 - 1),
        )
        .unwrap_err();
    assert_eq!(stale_batch.code(), STALE_LAYOUT_REVISION_CODE);
    assert_eq!(stale_batch.index(), None);

    // Matching revision succeeds and advances `layout_revision`.
    mux.set_split_ratio_checked_fenced_as(&Actor::local_user(), split_id, 0.3, Some(rev1)).unwrap();
    let (_, root_after, rev2, _, _) = first_screen_snapshot(&mux);
    assert_eq!(rev2, rev1 + 1);
    assert!((root_after.split_ratio(split_id).unwrap() - 0.3).abs() < 1e-4);

    // Stale viewport width & row heights fencing.
    let mux_rows = test_mux();
    let s1 = mux_rows.new_workspace(None, Some((80, 22))).unwrap();
    let r1 = mux_rows.with_state(|state| state.pane_of(s1.id).unwrap());
    let _r2 = mux_rows
        .new_row_with_options_as(&Actor::local_user(), r1, 500, Default::default(), None, None)
        .unwrap();
    let (col_id, row_ids, rev_rows) = mux_rows.with_state(|state| {
        let screen = &state.workspaces[0].screens[0];
        let col = &screen.layout_columns[0];
        (col.id, col.rows.iter().map(|r| r.id).collect::<Vec<_>>(), screen.layout_revision)
    });
    let stale_row_err = mux_rows
        .set_row_heights_fenced_as(
            &Actor::local_user(),
            col_id,
            &[(row_ids[0], 400), (row_ids[1], 600)],
            true,
            None,
            Some(rev_rows.saturating_sub(1)),
        )
        .unwrap_err();
    assert_eq!(stale_row_err.code(), Some(STALE_LAYOUT_REVISION_CODE));

    // Also verify `set_viewport_pane_width` fencing on two columns.
    let s_col2 = mux_rows.new_pane_right(r1, 0.5, Some((40, 22))).unwrap();
    let c2 = mux_rows.with_state(|state| state.pane_of(s_col2.id).unwrap());
    let rev_cols = mux_rows.with_state(|state| state.workspaces[0].screens[0].layout_revision);
    let stale_width_err = mux_rows
        .set_viewport_pane_width_checked_fenced_as(
            &Actor::local_user(),
            c2,
            0.4,
            Some(rev_cols.saturating_sub(1)),
        )
        .unwrap_err();
    assert_eq!(stale_width_err.code(), STALE_LAYOUT_REVISION_CODE);
    mux_rows
        .set_viewport_pane_width_checked_fenced_as(&Actor::local_user(), c2, 0.4, Some(rev_cols))
        .unwrap();
}

#[test]
fn deterministic_layout_race_property_fuzzer_1200_bursts() {
    struct Rng(u64);
    impl Rng {
        fn next_u64(&mut self) -> u64 {
            self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        }
        fn usize(&mut self, upper: usize) -> usize {
            if upper == 0 { 0 } else { (self.next_u64() as usize) % upper }
        }
        fn bool(&mut self) -> bool {
            (self.next_u64() & 1) == 1
        }
    }

    let mut rng = Rng(0xC0DE_2278_2281_CAFE);
    let mut stale_rejections: u64 = 0;
    let mut total_ops: u64 = 0;

    // 1,200 randomized bursts across fresh and reused screens: covers pure even chains,
    // mixed-axis splits, zoom/unzoom, swap, close-zoomed, scrolling columns, move-tab-to-split,
    // 1,200 independent seeded bursts (~13,000+ operations) exercising atomic split/close
    // equalization, zoom/unzoom, swaps, viewport columns, tab moves, and stale-revision writes.
    // Reuse a fresh Mux every 60 bursts (switching to a brand-new workspace each burst) to avoid
    // 1,200 redundant SQLite migrations while keeping every burst completely isolated.
    let mut mux = test_mux();
    let mut prev_revisions = HashMap::new();
    for burst in 0..1200u64 {
        if burst > 0 && burst % 60 == 0 {
            mux = test_mux();
            prev_revisions.clear();
        }
        let prev_workspaces: Vec<WorkspaceId> =
            mux.with_state(|state| state.workspaces.iter().map(|w| w.id).collect());
        let first = mux.new_workspace(None, Some((80, 22))).unwrap();
        for old_ws in prev_workspaces {
            let _ = mux.close_workspace_as(&Actor::local_user(), old_ws);
        }
        let p0 = mux.with_state(|state| state.pane_of(first.id).unwrap());
        let mut pure_horizontal_even = true;
        let mut rev_history: Vec<u64> = Vec::new();
        let mut tx_seq: u64 = 1;

        assert_screen_invariants(&mux, &mut prev_revisions);

        // First 300 bursts keep pure horizontal even chains to stress exact 1/k shares;
        // remaining 900 bursts exercise every mixed-axis / zoom / column / stale-write combination.
        let pure_mode = burst < 300;
        let steps = if pure_mode { 8 } else { 12 };

        for _ in 0..steps {
            total_ops += 1;
            let (panes, splits, rev, zoomed, has_cols) = mux.with_state(|state| {
                let screen = &state.workspaces[0].screens[0];
                let mut panes = Vec::new();
                screen.root.pane_ids(&mut panes);
                let mut splits = Vec::new();
                collect_splits(&screen.root, &mut splits);
                (
                    panes,
                    splits,
                    screen.layout_revision,
                    screen.zoomed_pane,
                    screen.layout_columns_active(),
                )
            });
            rev_history.push(rev);

            if pure_mode {
                let action = rng.usize(4);
                if action <= 1 && panes.len() < 6 {
                    let target = panes[rng.usize(panes.len())];
                    let before = rng.bool();
                    let _ = split_with_policy(
                        &mux,
                        target,
                        SplitDir::Right,
                        before,
                        Some(SplitSizingPolicy::Even),
                    );
                } else if action == 2 && panes.len() > 1 {
                    let target = panes[rng.usize(panes.len())];
                    mux.close_pane_with_sizing_as(
                        &Actor::local_user(),
                        target,
                        Some(CloseSizingPolicy { even: true, fit_columns: false }),
                    )
                    .expect("pure_mode close_pane_with_sizing_as must succeed for live pane");
                } else if !splits.is_empty() && rev_history.len() >= 2 {
                    // Attempt stale ratio write using an older layout_revision -> must fail cleanly!
                    let stale_rev = rev_history[rng.usize(rev_history.len() - 1)];
                    if stale_rev < rev {
                        let split = splits[rng.usize(splits.len())];
                        let before_ratio = mux.with_state(|state| {
                            state.workspaces[0].screens[0].root.split_ratio(split)
                        });
                        let err = mux
                            .set_split_ratio_checked_fenced_as(
                                &Actor::local_user(),
                                split,
                                0.17,
                                Some(stale_rev),
                            )
                            .unwrap_err();
                        assert_eq!(err.code(), STALE_LAYOUT_REVISION_CODE);
                        let after_ratio = mux.with_state(|state| {
                            state.workspaces[0].screens[0].root.split_ratio(split)
                        });
                        assert_eq!(before_ratio, after_ratio, "stale write mutated split ratio");
                        stale_rejections += 1;
                    }
                }
            } else {
                let action = rng.usize(11);
                match action {
                    0..=2 if panes.len() < 7 => {
                        let target = panes[rng.usize(panes.len())];
                        let dir = if rng.bool() { SplitDir::Right } else { SplitDir::Down };
                        let before = rng.bool();
                        let sizing = if rng.bool() {
                            Some(SplitSizingPolicy::Even)
                        } else {
                            Some(SplitSizingPolicy::Halve)
                        };
                        if dir != SplitDir::Right || sizing != Some(SplitSizingPolicy::Even) {
                            pure_horizontal_even = false;
                        }
                        let _ = split_with_policy(&mux, target, dir, before, sizing);
                    }
                    3..=4 if panes.len() > 1 => {
                        let target = panes[rng.usize(panes.len())];
                        let even = rng.bool();
                        let fit_columns = rng.bool();
                        if !even {
                            pure_horizontal_even = false;
                        }
                        let _ = mux.close_pane_with_sizing_as(
                            &Actor::local_user(),
                            target,
                            Some(CloseSizingPolicy { even, fit_columns }),
                        );
                    }
                    5 => {
                        let target = panes[rng.usize(panes.len())];
                        let mode = if zoomed.is_some() { ZoomMode::Off } else { ZoomMode::On };
                        let _ = mux.zoom_pane_as(&Actor::local_user(), Some(target), mode);
                    }
                    6 if panes.len() >= 2 => {
                        let a = panes[rng.usize(panes.len())];
                        let b = panes[rng.usize(panes.len())];
                        if a != b {
                            let _ = mux.swap_panes_as(&Actor::local_user(), a, b);
                        }
                    }
                    7 if !splits.is_empty() => {
                        let split = splits[rng.usize(splits.len())];
                        let ratio = 0.2 + (rng.usize(60) as f32) / 100.0;
                        if rev_history.len() >= 2 && rng.bool() {
                            let stale_rev = rev_history[rng.usize(rev_history.len() - 1)];
                            if stale_rev < rev {
                                let before_ratio = mux.with_state(|state| {
                                    state.workspaces[0].screens[0].root.split_ratio(split)
                                });
                                let res = mux.set_layout_sizes_in_transaction_checked_fenced_as(
                                    &Actor::local_user(),
                                    &[LayoutSizeValue::SplitRatio { split, ratio }],
                                    1,
                                    tx_seq,
                                    Some(stale_rev),
                                );
                                tx_seq += 1;
                                assert_eq!(res.unwrap_err().code(), STALE_LAYOUT_REVISION_CODE);
                                let after_ratio = mux.with_state(|state| {
                                    state.workspaces[0].screens[0].root.split_ratio(split)
                                });
                                assert_eq!(
                                    before_ratio, after_ratio,
                                    "stale batch write mutated ratio"
                                );
                                stale_rejections += 1;
                                continue;
                            }
                        }
                        pure_horizontal_even = false;
                        let _ = mux.set_split_ratio_checked_fenced_as(
                            &Actor::local_user(),
                            split,
                            ratio,
                            Some(rev),
                        );
                    }
                    8 if panes.len() < 5 => {
                        pure_horizontal_even = false;
                        let target = panes[rng.usize(panes.len())];
                        let width = 0.3 + (rng.usize(50) as f32) / 100.0;
                        let _ = mux.new_pane_right(target, width, Some((40, 22)));
                    }
                    9 if !has_cols && panes.len() < 6 => {
                        // Add a second tab to a pane and move-tab-to-split with Even policy.
                        let src = panes[rng.usize(panes.len())];
                        let dst = panes[rng.usize(panes.len())];
                        if let Ok(tab) = mux.new_tab(Some(src), None, None) {
                            let edge = match rng.usize(4) {
                                0 => TabDropEdge::Left,
                                1 => TabDropEdge::Right,
                                2 => {
                                    pure_horizontal_even = false;
                                    TabDropEdge::Top
                                }
                                _ => {
                                    pure_horizontal_even = false;
                                    TabDropEdge::Bottom
                                }
                            };
                            let _ = mux.move_tab_to_split_with_sizing_as(
                                &Actor::local_user(),
                                tab.id,
                                dst,
                                edge,
                                None,
                                Some(SplitSizingPolicy::Even),
                                false,
                                None,
                            );
                        }
                    }
                    10 if panes.len() < 6 => {
                        // Exercise closed.reopen interleaved with atomic close/split/resize ops.
                        pure_horizontal_even = false;
                        let req = serde_json::json!({
                            "protocol": "cmux.protocol/2",
                            "type": "request",
                            "id": format!("fuzz-reopen-{tx_seq}"),
                            "operation": "closed.reopen",
                            "idempotency_key": format!("fuzz-reopen-{burst}-{tx_seq}"),
                            "params": { "machine": "current", "session": "current" },
                        });
                        tx_seq += 1;
                        let _ =
                            crate::resource_router::handle_resource_message(&mux, &req.to_string());
                    }
                    _ => {}
                }
            }

            assert_screen_invariants(&mux, &mut prev_revisions);

            if pure_mode && pure_horizontal_even {
                let (_, root, _, zoomed_now, has_cols_now) = mux.with_state(|state| {
                    let s = &state.workspaces[0].screens[0];
                    (
                        s.id,
                        s.root.clone(),
                        s.layout_revision,
                        s.zoomed_pane,
                        s.layout_columns_active(),
                    )
                });
                if zoomed_now.is_none() && !has_cols_now {
                    let spans = leaf_spans(&root, SplitDir::Right);
                    let expected = 1.0 / (spans.len() as f64);
                    for (_, span) in &spans {
                        assert!(
                            (*span - expected).abs() < 1e-3,
                            "burst {burst}: pure even horizontal chain expected {expected:.4}, got {spans:?}"
                        );
                    }
                }
            }
        }
        let _ = p0;
    }

    assert!(total_ops >= 10_000, "expected >=10k fuzz ops, ran {total_ops}");
    assert!(stale_rejections >= 100, "expected >=100 stale rejections, saw {stale_rejections}");
}

#[test]
fn cmd_d_then_cmd_t_allows_unfenced_user_resize_while_rejecting_stale_fenced_write() {
    let mux = test_mux();
    let s1 = mux.new_workspace(None, Some((120, 40))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(s1.id).unwrap());

    // Cmd+D creates a second pane (bumping layout_revision).
    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let (_, _, rev_after_split, _, splits) = first_screen_snapshot(&mux);
    let split_id = splits[0];

    // Cmd+T opens a new tab in p2 (fencing layout undo).
    let _s3 = mux.new_tab_as(&Actor::local_user(), Some(p2), None, None).unwrap();

    // Another layout mutation advances revision further, making `rev_after_split` stale.
    mux.set_split_ratio_checked_fenced_as(&Actor::local_user(), split_id, 0.45, None).unwrap();

    // A stale automated fenced write with `rev_after_split` must be rejected cleanly.
    let stale_err = mux
        .set_split_ratio_checked_fenced_as(
            &Actor::local_user(),
            split_id,
            0.5,
            Some(rev_after_split),
        )
        .unwrap_err();
    assert_eq!(stale_err.code(), STALE_LAYOUT_REVISION_CODE);

    // Interactive user drags / pipelined key-repeat resizes omit `expected_layout_revision`
    // (`None`) and must all succeed in order without self-rejecting.
    for target in [0.40_f32, 0.35, 0.30] {
        mux.set_split_ratio_checked_fenced_as(&Actor::local_user(), split_id, target, None)
            .unwrap();
    }
    let (_, root_final, _, _, _) = first_screen_snapshot(&mux);
    assert!((root_final.split_ratio(split_id).unwrap() - 0.30).abs() < 1e-4);
}

#[test]
fn atomic_multi_tab_group_move_to_split_emptying_source_equalizes_chain() {
    let mux = test_mux();
    let s1 = mux.new_workspace(None, Some((120, 40))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(s1.id).unwrap());

    // Build 3 equal horizontal panes [p1, p2, p3].
    let p2 = split_with_policy(&mux, p1, SplitDir::Right, false, Some(SplitSizingPolicy::Even));
    let s2a = mux.with_state(|state| state.panes[&p2].tabs[0]);
    let p3 = split_with_policy(&mux, p2, SplitDir::Right, false, Some(SplitSizingPolicy::Even));

    // Add a second tab to p2 and group BOTH tabs of p2 together.
    let s2b = mux.new_tab_as(&Actor::local_user(), Some(p2), None, None).unwrap();
    let group = mux
        .create_tab_group_as(
            &Actor::local_user(),
            &[s2a, s2b.id],
            Some("grp".into()),
            None,
            None,
            None,
        )
        .unwrap();
    let group_id = group.group.as_ref().unwrap().id.clone();

    // Move the entire 2-tab group from p2 into a new right split of p3 with sizing: Even.
    // This empties & collapses p2 while splitting p3; the 3 resulting panes must equalize to 1/3.
    let moved = mux
        .move_tab_group_as(
            &Actor::local_user(),
            &group_id,
            TabGroupDestination::Split {
                pane: p3,
                edge: TabDropEdge::Right,
                ratio: None,
                sizing: Some(SplitSizingPolicy::Even),
            },
            None,
        )
        .unwrap();
    let new_pane = moved.pane.unwrap();
    let (_, root, _, _, _) = first_screen_snapshot(&mux);
    let mut panes = Vec::new();
    root.pane_ids(&mut panes);
    assert!(!panes.contains(&p2), "emptied source pane p2 must collapse");
    assert!(panes.contains(&new_pane), "new group split pane must exist");
    let spans = leaf_spans(&root, SplitDir::Right);
    assert_eq!(spans.len(), 3, "expected 3 equal horizontal panes: {spans:?}");
    for (_, span) in &spans {
        assert!((*span - (1.0 / 3.0)).abs() < 1e-3, "expected 1/3 each, got {spans:?}");
    }
}

#[test]
fn closing_pane_inside_multi_pane_stack_preserves_outer_split_ratio() {
    use crate::model::StackPanes;
    let mux = test_mux();
    let s1 = mux.new_workspace(None, Some((120, 40))).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(s1.id).unwrap());
    let before_screen = mux.with_state(|state| {
        let mut screen = state.workspaces[0].screens[0].clone();
        screen.root = Node::Split {
            id: 900,
            dir: SplitDir::Right,
            ratio: 0.72,
            a: Box::new(Node::Stack {
                panes: StackPanes::new(vec![p1, 901]).unwrap(),
                expanded: p1,
            }),
            b: Box::new(Node::Leaf(902)),
            divider_hidden: false,
        };
        screen
    });
    let mut after_screen = before_screen.clone();
    // Pane 901 closed while p1 stayed inside the stack cell; outer split stays at 0.72.
    after_screen.root = Node::Split {
        id: 900,
        dir: SplitDir::Right,
        ratio: 0.72,
        a: Box::new(Node::Leaf(p1)),
        b: Box::new(Node::Leaf(902)),
        divider_hidden: false,
    };
    crate::state::layout_sizing::apply_close_sizing_to_screen(
        &before_screen,
        &mut after_screen,
        CloseSizingPolicy { even: true, fit_columns: false },
    );
    assert!(
        (after_screen.root.split_ratio(900).unwrap() - 0.72).abs() < 1e-4,
        "closing a pane inside a surviving stack cell must not rewrite outer split ratio"
    );
}
