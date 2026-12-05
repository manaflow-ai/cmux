//! End-to-end behavioral tests for exact same-axis pane width/height
//! restoration on `closed.reopen` (`Cmd+Shift+T`): Cases A, B, and C,
//! multi-close + multi-reopen with tree reassociation and out-of-order
//! retargeting, nested perpendicular splits, Close Other Panes, viewport
//! columns, multi-row columns (`resource_screen_rows`), and legacy/corrupt
//! records without a valid `chain`.

use std::collections::HashMap;

use serde_json::{Value, json};

use super::closed_pane_chain::PaneChain;
use super::tests::{mutate, pane_id};
use crate::model::Node;
use crate::mux::*;
use crate::state::conversation_tabs::ConversationTabTarget;
use crate::state::conversation_tabs_store::ConversationTabRecord;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;
use crate::{SplitDir, SplitId};

const EPS: f64 = 1e-3;

fn pane_of(mux: &Mux, surface: SurfaceId) -> PaneId {
    mux.with_state(|state| state.pane_of(surface).unwrap())
}

fn first_tab_of(mux: &Mux, pane: PaneId) -> SurfaceId {
    mux.with_state(|state| state.panes[&pane].tabs[0])
}

fn screen_of_workspace(mux: &Mux, name: &str) -> ScreenId {
    mux.with_state(|state| state.workspaces.iter().find(|w| w.name == name).unwrap().screens[0].id)
}

/// Flattens `node` along `axis` into `(leaf_panes, share)` cells summing to `1.0`.
fn flatten_shares(node: &Node, axis: SplitDir, span: f64, out: &mut Vec<(Vec<PaneId>, f64)>) {
    match node {
        Node::Split { dir, ratio, a, b, .. } if *dir == axis => {
            let r = f64::from(*ratio);
            flatten_shares(a, axis, span * r, out);
            flatten_shares(b, axis, span * (1.0 - r), out);
        }
        _ => out.push((node.pane_ids_vec(), span)),
    }
}

fn screen_shares(mux: &Mux, name: &str, axis: SplitDir) -> Vec<f64> {
    mux.with_state(|state| {
        let screen = &state.workspaces.iter().find(|w| w.name == name).unwrap().screens[0];
        let mut cells = Vec::new();
        flatten_shares(&screen.root, axis, 1.0, &mut cells);
        cells.into_iter().map(|(_, share)| share).collect()
    })
}

fn named_shares(mux: &Arc<Mux>, name: &str, axis: SplitDir) -> HashMap<String, f64> {
    let entries = mux.with_state(|state| {
        let screen = &state.workspaces.iter().find(|w| w.name == name).unwrap().screens[0];
        let mut cells = Vec::new();
        flatten_shares(&screen.root, axis, 1.0, &mut cells);
        cells
            .into_iter()
            .map(|(panes, share)| {
                let surface = state.panes[&panes[0]].tabs[0];
                let tab = state.resource_indexes.tab_ids[&surface].to_string();
                (tab, share)
            })
            .collect::<Vec<_>>()
    });
    entries
        .into_iter()
        .map(|(tab, share)| {
            let info = super::tests::read(mux, "tab.get", json!({"tab": tab}));
            (info["name"].as_str().unwrap().to_string(), share)
        })
        .collect()
}

fn assert_shares_eq(actual: &[f64], expected: &[f64], context: &str) {
    assert_eq!(actual.len(), expected.len(), "{context}: actual={actual:?} expected={expected:?}");
    for (i, (a, e)) in actual.iter().zip(expected).enumerate() {
        assert!(
            (a - e).abs() <= EPS,
            "{context}: cell {i} actual={a:.6} expected={e:.6} (all actual={actual:?})"
        );
    }
}

/// Applies target cell shares to every `axis`-split in `root` via `mux.set_split_ratio`.
fn apply_chain_shares(mux: &Arc<Mux>, name: &str, axis: SplitDir, target: &[f64]) {
    let updates = mux.with_state(|state| {
        let root = &state.workspaces.iter().find(|w| w.name == name).unwrap().screens[0].root;
        refold_expected(root, axis, target)
    });
    for (split, ratio) in updates {
        assert!(mux.set_split_ratio(split, ratio), "failed setting split {split} to {ratio}");
    }
}

/// Simulates the Mac app's close-equalization (`layout.splitSizing == .even`).
fn equalize_screen(mux: &Arc<Mux>, name: &str, axis: SplitDir) {
    let count = screen_shares(mux, name, axis).len();
    if count >= 2 {
        apply_chain_shares(mux, name, axis, &vec![1.0 / (count as f64); count]);
    }
}

fn refold_expected(node: &Node, axis: SplitDir, weights: &[f64]) -> Vec<(SplitId, f32)> {
    fn walk(
        node: &Node,
        axis: SplitDir,
        weights: &[f64],
        cursor: &mut usize,
        out: &mut Vec<(SplitId, f32)>,
    ) -> f64 {
        match node {
            Node::Split { id, dir, a, b, .. } if *dir == axis => {
                let left = walk(a, axis, weights, cursor, out);
                let right = walk(b, axis, weights, cursor, out);
                out.push((*id, ((left / (left + right)) as f32).clamp(0.05, 0.95)));
                left + right
            }
            _ => {
                let w = weights[*cursor];
                *cursor += 1;
                w
            }
        }
    }
    let mut out = Vec::new();
    let mut cursor = 0;
    walk(node, axis, weights, &mut cursor, &mut out);
    assert_eq!(cursor, weights.len());
    out
}

/// Builds 4 panes `[p1, p2, p3, p4]` along `dir` by repeated splitting of the rightmost pane,
/// then sets their shares to `shares`.
fn make_four_terminal_panes(
    mux: &Arc<Mux>,
    name: &str,
    dir: SplitDir,
    shares: &[f64; 4],
) -> [PaneId; 4] {
    let s1 = mux.new_workspace(Some(name.to_string()), None).unwrap().id;
    assert!(mux.rename_surface(s1, "p1".into()));
    let p1 = pane_of(mux, s1);
    let s2 = mux.split(p1, dir, None).unwrap().id;
    assert!(mux.rename_surface(s2, "p2".into()));
    let p2 = pane_of(mux, s2);
    let s3 = mux.split(p2, dir, None).unwrap().id;
    assert!(mux.rename_surface(s3, "p3".into()));
    let p3 = pane_of(mux, s3);
    let s4 = mux.split(p3, dir, None).unwrap().id;
    assert!(mux.rename_surface(s4, "p4".into()));
    let p4 = pane_of(mux, s4);
    apply_chain_shares(mux, name, dir, shares);
    assert_shares_eq(&screen_shares(mux, name, dir), shares, "fixture setup");
    [p1, p2, p3, p4]
}

fn new_browser_split(mux: &Arc<Mux>, target: PaneId, name: &str) -> (SurfaceId, PaneId) {
    let record = crate::workspace_registry::FrontendBrowserRecord {
        engine: "cef".into(),
        url: format!("https://example.com/{name}"),
        title: None,
        favicon_url: None,
        profile_id: None,
        owner: None,
    };
    let split = TabSplit {
        pane: target,
        direction: "right",
        pane_id: None,
        split_id: None,
        ratio: None,
        around: None,
        reopen_chain: None,
        sizing: None,
    };
    let surface = mux
        .new_frontend_browser_tab_split_as(&crate::Actor::local_user(), split, record, None)
        .unwrap()
        .id;
    assert!(mux.rename_surface(surface, name.into()));
    (surface, pane_of(mux, surface))
}

fn new_conversation_split(mux: &Arc<Mux>, target: PaneId, name: &str) -> (SurfaceId, PaneId) {
    let record = ConversationTabRecord::from_wire(&json!({
        "page": "markdown",
        "route": format!("/notes/{name}.md"),
    }))
    .unwrap();
    let split = TabSplit {
        pane: target,
        direction: "right",
        pane_id: None,
        split_id: None,
        ratio: None,
        around: None,
        reopen_chain: None,
        sizing: None,
    };
    let surface = mux
        .new_conversation_tab_as(
            &crate::Actor::local_user(),
            ConversationTabTarget::Split(split),
            record,
            None,
            None,
            None,
        )
        .unwrap()
        .surface
        .id;
    assert!(mux.rename_surface(surface, name.into()));
    (surface, pane_of(mux, surface))
}

#[test]
fn equal_four_panes_close_any_and_equalize_restores_exact_quarters_terminal() {
    for close_idx in [3_usize, 2, 1, 0] {
        let mux = Mux::new_for_test("reopen-eq-term", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let panes = make_four_terminal_panes(&mux, "w", SplitDir::Right, &[0.25; 4]);
        let screen = screen_of_workspace(&mux, "w");
        assert!(mux.close_surface(first_tab_of(&mux, panes[close_idx])).unwrap());
        equalize_screen(&mux, "w", SplitDir::Right);
        assert_shares_eq(&screen_shares(&mux, "w", SplitDir::Right), &[1.0 / 3.0; 3], "equalized");

        let events = mux.subscribe();
        mutate(&mux, "closed.reopen", json!({}), &format!("reopen-{close_idx}"));
        let layout_events = events
            .try_iter()
            .filter(|ev| matches!(ev, MuxEvent::LayoutChanged(s, _) if *s == screen))
            .count();
        assert_eq!(layout_events, 1, "close_idx={close_idx} must emit one atomic layout-changed");
        assert_shares_eq(
            &screen_shares(&mux, "w", SplitDir::Right),
            &[0.25; 4],
            &format!("terminal close_idx={close_idx}"),
        );

        // Path 2 must forget layout undo just like Path 1.
        let active = mux.with_state(|state| {
            state.workspaces.iter().find(|w| w.name == "w").unwrap().screens[0].active_pane
        });
        let err = mux.undo_layout(active, None, false).unwrap_err();
        assert_eq!(err.downcast_ref::<LayoutUndoError>(), Some(&LayoutUndoError::Unavailable));
        mux.shutdown();
    }
}

#[test]
fn equal_four_panes_direct_split_browser_and_conversation_restore_atomically() {
    for kind in ["browser", "conversation"] {
        let mux = Mux::new_for_test("reopen-eq-direct", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let s1 = mux.new_workspace(Some("w".into()), None).unwrap().id;
        let p1 = pane_of(&mux, s1);
        let (_, p2) = new_browser_split(&mux, p1, "b2");
        let (_, p3) = new_browser_split(&mux, p2, "b3");
        let (s4, _p4) = if kind == "browser" {
            new_browser_split(&mux, p3, "b4")
        } else {
            new_conversation_split(&mux, p3, "c4")
        };
        apply_chain_shares(&mux, "w", SplitDir::Right, &[0.25; 4]);
        let screen = screen_of_workspace(&mux, "w");

        assert!(mux.close_surface(s4).unwrap());
        equalize_screen(&mux, "w", SplitDir::Right);

        let events = mux.subscribe();
        mutate(&mux, "closed.reopen", json!({}), &format!("reopen-{kind}"));
        let collected: Vec<MuxEvent> = events.try_iter().collect();
        let layout_events = collected
            .iter()
            .filter(|ev| matches!(ev, MuxEvent::LayoutChanged(s, _) if *s == screen))
            .count();
        assert_eq!(layout_events, 1, "{kind}: one atomic layout-changed");
        let neighbor_tab_adds = collected
            .iter()
            .filter(|ev| {
                matches!(
                    ev,
                    MuxEvent::TreeDelta(d)
                        if d.pane == Some(p3)
                            && matches!(d.kind, TreeDeltaKind::TabAdded | TreeDeltaKind::TabClosed)
                )
            })
            .count();
        assert_eq!(neighbor_tab_adds, 0, "{kind}: direct split must never touch neighbor strip");
        assert_shares_eq(&screen_shares(&mux, "w", SplitDir::Right), &[0.25; 4], kind);
        mux.shutdown();
    }
}

#[test]
fn custom_resized_widths_restore_after_equalized_raw_and_proportional_close() {
    let custom = [0.15, 0.35, 0.20, 0.30];
    for mode in ["equalized", "raw", "proportional"] {
        for close_idx in [0_usize, 1, 2, 3] {
            let mux = Mux::new_for_test("reopen-custom", SurfaceOptions::default());
            mux.new_workspace(Some("keeper".into()), None).unwrap();
            let panes = make_four_terminal_panes(&mux, "w", SplitDir::Right, &custom);
            assert!(mux.close_surface(first_tab_of(&mux, panes[close_idx])).unwrap());
            match mode {
                "equalized" => equalize_screen(&mux, "w", SplitDir::Right),
                "raw" => {} // keep daemon's un-equalized raw_post tree
                "proportional" => {
                    let rem = 1.0 - custom[close_idx];
                    let prop: Vec<f64> = custom
                        .iter()
                        .enumerate()
                        .filter(|(i, _)| *i != close_idx)
                        .map(|(_, w)| w / rem)
                        .collect();
                    apply_chain_shares(&mux, "w", SplitDir::Right, &prop);
                }
                _ => unreachable!(),
            }
            mutate(&mux, "closed.reopen", json!({}), &format!("reopen-{mode}-{close_idx}"));
            assert_shares_eq(
                &screen_shares(&mux, "w", SplitDir::Right),
                &custom,
                &format!("mode={mode} close_idx={close_idx}"),
            );
            mux.shutdown();
        }
    }
}

#[test]
fn multi_close_and_reopen_restores_custom_widths_across_orders_and_reassociation() {
    let custom = [0.15, 0.35, 0.20, 0.30];
    // (first_close, second_close, equalize_between, equalize_after_second)
    let cases = [
        (3_usize, 2_usize, true, true, "p4-then-p3-eq"),
        (3, 2, false, true, "p4-then-p3-burst-then-eq"),
        (3, 2, false, false, "p4-then-p3-raw-burst"),
        (1, 2, true, true, "middle-p2-then-p3-reassoc-eq"),
        (1, 2, false, true, "middle-p2-then-p3-reassoc-burst"),
        (3, 1, true, true, "out-of-order-p4-then-p2-eq"),
        (3, 1, false, true, "out-of-order-p4-then-p2-burst"),
    ];
    for (first, second, eq_mid, eq_end, label) in cases {
        let mux = Mux::new_for_test("reopen-multi", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let panes = make_four_terminal_panes(&mux, "w", SplitDir::Right, &custom);
        assert!(mux.close_surface(first_tab_of(&mux, panes[first])).unwrap());
        if eq_mid {
            equalize_screen(&mux, "w", SplitDir::Right);
        }
        assert!(mux.close_surface(first_tab_of(&mux, panes[second])).unwrap());
        if eq_end {
            equalize_screen(&mux, "w", SplitDir::Right);
        }
        mutate(&mux, "closed.reopen", json!({}), &format!("r1-{label}"));
        mutate(&mux, "closed.reopen", json!({}), &format!("r2-{label}"));
        assert_shares_eq(&screen_shares(&mux, "w", SplitDir::Right), &custom, label);
        mux.shutdown();
    }
}

#[test]
fn vertical_chain_multi_close_restores_exact_heights() {
    let custom = [0.18, 0.27, 0.33, 0.22];
    let mux = Mux::new_for_test("reopen-vert", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let panes = make_four_terminal_panes(&mux, "v", SplitDir::Down, &custom);
    assert!(mux.close_surface(first_tab_of(&mux, panes[0])).unwrap());
    equalize_screen(&mux, "v", SplitDir::Down);
    assert!(mux.close_surface(first_tab_of(&mux, panes[2])).unwrap());
    equalize_screen(&mux, "v", SplitDir::Down);
    mutate(&mux, "closed.reopen", json!({}), "r1");
    mutate(&mux, "closed.reopen", json!({}), "r2");
    assert_shares_eq(&screen_shares(&mux, "v", SplitDir::Down), &custom, "vertical heights");
    mux.shutdown();
}

#[test]
fn post_close_user_resize_and_structural_change_scale_surviving_panes_case_b() {
    let mux = Mux::new_for_test("reopen-case-b-resize", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let panes = make_four_terminal_panes(&mux, "w", SplitDir::Right, &[0.25; 4]);
    assert!(mux.close_surface(first_tab_of(&mux, panes[3])).unwrap());
    // User resizes surviving panes after equalization.
    let resized = [0.383, 0.3085, 0.3085];
    apply_chain_shares(&mux, "w", SplitDir::Right, &resized);

    mutate(&mux, "closed.reopen", json!({}), "reopen-resized");
    let expected = [0.383 * 0.75, 0.3085 * 0.75, 0.3085 * 0.75, 0.25];
    assert_shares_eq(&screen_shares(&mux, "w", SplitDir::Right), &expected, "case B resize");
    mux.shutdown();

    // Structural change: user adds another horizontal pane while p4 is closed.
    let mux = Mux::new_for_test("reopen-case-b-struct", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let s1 = mux.new_workspace(Some("w".into()), None).unwrap().id;
    let p1 = pane_of(&mux, s1);
    let s2 = mux.split(p1, SplitDir::Right, None).unwrap().id;
    let p2 = pane_of(&mux, s2);
    apply_chain_shares(&mux, "w", SplitDir::Right, &[0.30, 0.70]);
    assert!(mux.close_surface(first_tab_of(&mux, p2)).unwrap());
    let _p3 = pane_of(&mux, mux.split(p1, SplitDir::Right, None).unwrap().id);
    apply_chain_shares(&mux, "w", SplitDir::Right, &[0.40, 0.60]);

    mutate(&mux, "closed.reopen", json!({}), "reopen-struct");
    assert_shares_eq(
        &screen_shares(&mux, "w", SplitDir::Right),
        &[0.40 * 0.30, 0.70, 0.60 * 0.30],
        "case B extra sibling",
    );
    mux.shutdown();
}

#[test]
fn nested_perpendicular_splits_are_untouched_and_tolerate_inner_edits() {
    let mux = Mux::new_for_test("reopen-nested", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let s1a = mux.new_workspace(Some("n".into()), None).unwrap().id;
    let p1a = pane_of(&mux, s1a);
    let p2 = pane_of(&mux, mux.split(p1a, SplitDir::Right, None).unwrap().id);
    let p3 = pane_of(&mux, mux.split(p2, SplitDir::Right, None).unwrap().id);
    let p1b = pane_of(&mux, mux.split(p1a, SplitDir::Down, None).unwrap().id);
    assert!(mux.set_ratio(p1a, SplitDir::Down, 0.32));
    apply_chain_shares(&mux, "n", SplitDir::Right, &[0.20, 0.35, 0.45]);

    // Close p2, equalize horizontally, and split inside the surviving perpendicular cell.
    assert!(mux.close_surface(first_tab_of(&mux, p2)).unwrap());
    equalize_screen(&mux, "n", SplitDir::Right);
    let _p1c = pane_of(&mux, mux.split(p1a, SplitDir::Down, None).unwrap().id);
    assert!(mux.set_ratio(p1a, SplitDir::Down, 0.61));

    mutate(&mux, "closed.reopen", json!({}), "reopen-p2");
    assert_shares_eq(&screen_shares(&mux, "n", SplitDir::Right), &[0.20, 0.35, 0.45], "horiz");
    let vert_shares = mux.with_state(|state| {
        let root = &state.workspaces.iter().find(|w| w.name == "n").unwrap().screens[0].root;
        let Node::Split { a, .. } = root else { panic!("expected horizontal root") };
        let mut cells = Vec::new();
        flatten_shares(a, SplitDir::Down, 1.0, &mut cells);
        cells.into_iter().map(|(_, s)| s).collect::<Vec<_>>()
    });
    assert_shares_eq(&vert_shares, &[0.32 * 0.61, 0.32 * 0.39, 0.68], "inner vertical intact");
    assert!(mux.close_surface(first_tab_of(&mux, p1b)).unwrap());
    mutate(&mux, "closed.reopen", json!({}), "reopen-p1b");
    let _ = p3;
    mux.shutdown();

    // Closing a pane inside a surviving perpendicular cell while p2 is closed still matches Case A.
    let mux = Mux::new_for_test("reopen-nested-shrink", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let s1a = mux.new_workspace(Some("ns".into()), None).unwrap().id;
    let p1a = pane_of(&mux, s1a);
    let p2 = pane_of(&mux, mux.split(p1a, SplitDir::Right, None).unwrap().id);
    let _p3 = pane_of(&mux, mux.split(p2, SplitDir::Right, None).unwrap().id);
    let p1b = pane_of(&mux, mux.split(p1a, SplitDir::Down, None).unwrap().id);
    apply_chain_shares(&mux, "ns", SplitDir::Right, &[0.22, 0.33, 0.45]);
    assert!(mux.close_surface(first_tab_of(&mux, p2)).unwrap());
    let p2_closed = super::tests::read(&mux, "closed.list", json!({}))[0]["id"].clone();
    equalize_screen(&mux, "ns", SplitDir::Right);
    assert!(mux.close_surface(first_tab_of(&mux, p1b)).unwrap());
    mutate(&mux, "closed.reopen", json!({"closed": p2_closed}), "reopen-p2-after-p1b-close");
    assert_shares_eq(&screen_shares(&mux, "ns", SplitDir::Right), &[0.22, 0.33, 0.45], "shrink");
    mux.shutdown();

    // Closing a pane whose immediate sibling is a perpendicular split (`around = s_vert`)
    // inside a 3-cell horizontal chain: pd | (pa | (pb / pc)).
    let mux = Mux::new_for_test("reopen-nested-around", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let sd = mux.new_workspace(Some("a".into()), None).unwrap().id;
    let pd = pane_of(&mux, sd);
    let sa = mux.split(pd, SplitDir::Right, None).unwrap().id;
    let pa = pane_of(&mux, sa);
    let pb = pane_of(&mux, mux.split(pa, SplitDir::Right, None).unwrap().id);
    let _pc = pane_of(&mux, mux.split(pb, SplitDir::Down, None).unwrap().id);
    assert!(mux.set_ratio(pb, SplitDir::Down, 0.28));
    apply_chain_shares(&mux, "a", SplitDir::Right, &[0.25, 0.25, 0.50]);
    let s_vert_pub = mux.with_state(|state| {
        let root = &state.workspaces.iter().find(|w| w.name == "a").unwrap().screens[0].root;
        let split = root.deepest_split_for_pane(pb, SplitDir::Down).unwrap();
        state.resource_indexes.split_ids[&split].to_string()
    });
    assert!(mux.close_surface(sa).unwrap());
    let stored: Value = mux
        .read_registry_state(|conn| {
            let raw: String = conn.query_row(
                "SELECT record_json FROM closed_groups ORDER BY seq DESC LIMIT 1",
                [],
                |row| row.get(0),
            )?;
            Ok(serde_json::from_str(&raw)?)
        })
        .unwrap();
    assert_eq!(
        stored["members"][0]["split"]["around"].as_str(),
        Some(s_vert_pub.as_str()),
        "pa's sibling must be vertical split pb/pc so `around` is populated: {stored}"
    );
    equalize_screen(&mux, "a", SplitDir::Right);
    mutate(&mux, "closed.reopen", json!({}), "reopen-pa");
    assert_shares_eq(&screen_shares(&mux, "a", SplitDir::Right), &[0.25, 0.25, 0.50], "around");
    let pb_ratio = mux.with_state(|state| {
        let root = &state.workspaces.iter().find(|w| w.name == "a").unwrap().screens[0].root;
        let split = root.deepest_split_for_pane(pb, SplitDir::Down).unwrap();
        root.split_ratio(split).unwrap()
    });
    assert!((f64::from(pb_ratio) - 0.28).abs() <= EPS, "vertical ratio changed: {pb_ratio}");
    mux.shutdown();

    // Case B perpendicular wrap: close p4 from 4-pane horizontal chain [0.25; 4] (parent ratio 0.5),
    // split surviving neighbor p3 vertically (p3 / p3b) inside outer Right chain, then reopen p4.
    // Reopened split inside (p3 | p4') / p3b must keep parent-relative 0.5 instead of outer 0.25.
    let mux = Mux::new_for_test("reopen-perp-wrap", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let panes = make_four_terminal_panes(&mux, "pw", SplitDir::Right, &[0.25; 4]);
    let p3 = panes[2];
    assert!(mux.close_surface(first_tab_of(&mux, panes[3])).unwrap());
    equalize_screen(&mux, "pw", SplitDir::Right);
    let _p3b = pane_of(&mux, mux.split(p3, SplitDir::Down, None).unwrap().id);
    mutate(&mux, "closed.reopen", json!({}), "reopen-p4-in-vert");
    let inner_ratio = mux.with_state(|state| {
        let root = &state.workspaces.iter().find(|w| w.name == "pw").unwrap().screens[0].root;
        let split = root.deepest_split_for_pane(p3, SplitDir::Right).unwrap();
        root.split_ratio(split).unwrap()
    });
    assert!(
        (f64::from(inner_ratio) - 0.5).abs() <= EPS,
        "expected parent-relative 0.50 inside p3's vertical cell, got {inner_ratio}"
    );
    assert_shares_eq(
        &screen_shares(&mux, "pw", SplitDir::Right),
        &[1.0 / 3.0; 3],
        "outer horizontal chain untouched",
    );
    mux.shutdown();
}

#[test]
fn close_other_panes_single_gesture_restores_exact_custom_widths() {
    let custom = [0.10, 0.20, 0.30, 0.40];
    let names = ["p1", "p2", "p3", "p4"];
    // Keep p4 (acyclic neighbor chain) AND keep p1 (cyclic neighbors among p2, p3, p4).
    for keep_idx in [3_usize, 0, 2] {
        let mux = Mux::new_for_test("reopen-close-others", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let panes = make_four_terminal_panes(&mux, "b", SplitDir::Right, &custom);
        let anchor = pane_id(&mux, first_tab_of(&mux, panes[keep_idx]));
        mutate(
            &mux,
            "layout.bulk",
            json!({"verb": "close", "level": "pane", "selector": "others", "anchor": anchor}),
            &format!("close-others-{keep_idx}"),
        );
        mutate(&mux, "closed.reopen", json!({}), &format!("reopen-others-{keep_idx}"));
        let got = named_shares(&mux, "b", SplitDir::Right);
        assert_eq!(got.len(), 4, "keep_idx={keep_idx}: {got:?}");
        for (label, expected) in names.iter().zip(custom) {
            let actual = got[*label];
            assert!(
                (actual - expected).abs() <= EPS,
                "keep_idx={keep_idx} pane={label}: actual={actual:.6} expected={expected:.6} all={got:?}"
            );
        }
        mux.shutdown();
    }
}

#[test]
fn close_panes_to_right_respects_unmodified_and_resized_anchors() {
    let custom = [0.10, 0.20, 0.30, 0.40];
    for (mode, resized_anchors) in [("equalized", false), ("raw", false), ("resized", true)] {
        let mux = Mux::new_for_test("reopen-close-right", SurfaceOptions::default());
        mux.new_workspace(Some("keeper".into()), None).unwrap();
        let panes = make_four_terminal_panes(&mux, "r", SplitDir::Right, &custom);
        let ids = vec![
            pane_id(&mux, first_tab_of(&mux, panes[2])),
            pane_id(&mux, first_tab_of(&mux, panes[3])),
        ];
        mutate(
            &mux,
            "layout.bulk",
            json!({"verb": "close", "level": "pane", "selector": "selection", "ids": ids}),
            &format!("close-right-{mode}"),
        );
        if mode == "equalized" {
            equalize_screen(&mux, "r", SplitDir::Right);
        } else if resized_anchors {
            apply_chain_shares(&mux, "r", SplitDir::Right, &[0.80, 0.20]);
        }
        mutate(&mux, "closed.reopen", json!({}), &format!("reopen-right-{mode}"));
        let got = named_shares(&mux, "r", SplitDir::Right);
        if resized_anchors {
            // Surviving p1:p2 ratio stays 4:1 instead of snapping back to 1:2.
            let ratio = got["p1"] / got["p2"];
            assert!((ratio - 4.0).abs() <= 0.02, "expected 4:1 ratio, got {got:?}");
        } else {
            for (label, expected) in ["p1", "p2", "p3", "p4"].iter().zip(custom) {
                assert!(
                    (got[*label] - expected).abs() <= EPS,
                    "mode={mode} {label}: actual={} expected={expected} all={got:?}",
                    got[*label]
                );
            }
        }
        mux.shutdown();
    }
}

#[test]
fn viewport_columns_scope_chain_to_column_and_skip_sole_pane_columns() {
    let mux = Mux::new_for_test("reopen-viewport-col", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let s_dock = mux.new_workspace(Some("vc".into()), None).unwrap().id;
    let dock_pane = pane_of(&mux, s_dock);
    let c1_tab = mux.new_tab(Some(dock_pane), None, None).unwrap().id;
    let p1 = mux.move_tab_to_column(c1_tab, dock_pane, None, Some(0.8), None, None).unwrap().pane;
    assert!(mux.set_viewport_pane_width(dock_pane, 0.35));
    let dock = crate::model::ColumnDock {
        role: Some(crate::model::DockRole::AgentChat),
        ..crate::model::ColumnDock::new(
            crate::model::DockEdge::Left,
            crate::model::DockMode::Docked,
        )
    };
    mux.set_column_dock(dock_pane, Some(dock), None).unwrap();

    // Split inside column 1 into 3 panes at custom widths [0.20, 0.50, 0.30].
    let p2 = pane_of(&mux, mux.split(p1, SplitDir::Right, None).unwrap().id);
    let p3 = pane_of(&mux, mux.split(p2, SplitDir::Right, None).unwrap().id);
    let col_updates = mux.with_state(|state| {
        let col =
            &state.workspaces.iter().find(|w| w.name == "vc").unwrap().screens[0].layout_columns[1];
        refold_expected(&col.root, SplitDir::Right, &[0.20, 0.50, 0.30])
    });
    for (split, ratio) in col_updates {
        assert!(mux.set_split_ratio(split, ratio));
    }
    // Add a third sole-pane column at width 0.60.
    let c2_tab = mux.new_tab(Some(p1), None, None).unwrap().id;
    let sole = mux.move_tab_to_column(c2_tab, p1, None, Some(0.6), None, None).unwrap().pane;

    // Close p3 inside column 1 and equalize column 1's remaining two panes to [0.5, 0.5].
    assert!(mux.close_surface(first_tab_of(&mux, p3)).unwrap());
    let s12 = mux.with_state(|state| {
        let col =
            &state.workspaces.iter().find(|w| w.name == "vc").unwrap().screens[0].layout_columns[1];
        col.root.deepest_split_for_pane(p1, SplitDir::Right).unwrap()
    });
    assert!(mux.set_split_ratio(s12, 0.5));

    mutate(&mux, "closed.reopen", json!({}), "reopen-col-split");
    let (col_widths, inner_shares) = mux.with_state(|state| {
        let cols =
            &state.workspaces.iter().find(|w| w.name == "vc").unwrap().screens[0].layout_columns;
        let widths: Vec<f64> = cols.iter().map(|c| f64::from(c.width)).collect();
        let mut cells = Vec::new();
        flatten_shares(&cols[1].root, SplitDir::Right, 1.0, &mut cells);
        (widths, cells.into_iter().map(|(_, s)| s).collect::<Vec<_>>())
    });
    assert_shares_eq(&col_widths, &[0.35, 0.80, 0.60], "column widths untouched");
    assert_shares_eq(&inner_shares, &[0.20, 0.50, 0.30], "inner column shares restored");

    // Closing the sole-pane column must NOT record a cross-column `chain`.
    assert!(mux.close_surface(first_tab_of(&mux, sole)).unwrap());
    let stored: Value = mux
        .read_registry_state(|conn| {
            let raw: String = conn.query_row(
                "SELECT record_json FROM closed_groups ORDER BY seq DESC LIMIT 1",
                [],
                |row| row.get(0),
            )?;
            Ok(serde_json::from_str(&raw)?)
        })
        .unwrap();
    assert!(
        stored["members"][0]["split"].get("chain").is_none(),
        "sole-pane column must not record cross-column chain: {stored}"
    );
    mux.shutdown();
}

#[test]
fn multi_row_column_scopes_vertical_chain_inside_row() {
    let mux = Mux::new_for_test("reopen-rows", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let s1 = mux.new_workspace(Some("rc".into()), None).unwrap().id;
    let r0_p1 = pane_of(&mux, s1);
    let r1_surface = mux
        .new_row_with_options(r0_p1, 400, TerminalSpawnOptions::new(None, Vec::new()), None, None)
        .unwrap()
        .id;
    let r1_pane = pane_of(&mux, r1_surface);

    // Split vertically inside row 0 into 3 panes at [0.20, 0.30, 0.50].
    let r0_p2 = pane_of(&mux, mux.split(r0_p1, SplitDir::Down, None).unwrap().id);
    let r0_p3 = pane_of(&mux, mux.split(r0_p2, SplitDir::Down, None).unwrap().id);
    let updates = mux.with_state(|state| {
        let col =
            &state.workspaces.iter().find(|w| w.name == "rc").unwrap().screens[0].layout_columns[0];
        let (_, r0_tree) = &col.row_trees()[0];
        refold_expected(r0_tree, SplitDir::Down, &[0.20, 0.30, 0.50])
    });
    for (split, ratio) in updates {
        assert!(mux.set_split_ratio(split, ratio));
    }

    assert!(mux.close_surface(first_tab_of(&mux, r0_p3)).unwrap());
    let s_inner = mux.with_state(|state| {
        let col =
            &state.workspaces.iter().find(|w| w.name == "rc").unwrap().screens[0].layout_columns[0];
        col.row_trees()[0].1.deepest_split_for_pane(r0_p1, SplitDir::Down).unwrap()
    });
    assert!(mux.set_split_ratio(s_inner, 0.5));

    mutate(&mux, "closed.reopen", json!({}), "reopen-in-row");
    let (row_heights, r0_shares) = mux.with_state(|state| {
        let col =
            &state.workspaces.iter().find(|w| w.name == "rc").unwrap().screens[0].layout_columns[0];
        let heights: Vec<u16> = col.rows.iter().map(|r| r.height).collect();
        let mut cells = Vec::new();
        flatten_shares(&col.row_trees()[0].1, SplitDir::Down, 1.0, &mut cells);
        (heights, cells.into_iter().map(|(_, s)| s).collect::<Vec<_>>())
    });
    assert_eq!(row_heights, vec![1000, 400], "row heights untouched");
    assert_shares_eq(&r0_shares, &[0.20, 0.30, 0.50], "row 0 vertical shares restored");

    // Closing the sole-pane second row must NOT record a cross-row `chain`.
    assert!(mux.close_surface(first_tab_of(&mux, r1_pane)).unwrap());
    let stored: Value = mux
        .read_registry_state(|conn| {
            let raw: String = conn.query_row(
                "SELECT record_json FROM closed_groups ORDER BY seq DESC LIMIT 1",
                [],
                |row| row.get(0),
            )?;
            Ok(serde_json::from_str(&raw)?)
        })
        .unwrap();
    assert!(
        stored["members"][0]["split"].get("chain").is_none(),
        "sole-pane row must not record cross-row chain: {stored}"
    );
    mux.shutdown();
}

#[test]
fn legacy_and_corrupt_chain_records_fall_back_to_split_ratio() {
    let mux = Mux::new_for_test("reopen-legacy", SurfaceOptions::default());
    mux.new_workspace(Some("keeper".into()), None).unwrap();
    let panes = make_four_terminal_panes(&mux, "l", SplitDir::Right, &[0.25; 4]);
    assert!(mux.close_surface(first_tab_of(&mux, panes[3])).unwrap());
    equalize_screen(&mux, "l", SplitDir::Right);

    // Strip `chain` to simulate a pre-upgrade `closed_groups` row.
    {
        let registry = mux.workspace_registry.lock().unwrap();
        let conn = registry.connection.get();
        let (id, raw): (String, String) = conn
            .query_row(
                "SELECT closed_id, record_json FROM closed_groups ORDER BY seq DESC LIMIT 1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        let mut record: Value = serde_json::from_str(&raw).unwrap();
        record["members"][0]["split"].as_object_mut().unwrap().remove("chain");
        conn.execute(
            "UPDATE closed_groups SET record_json = ?2 WHERE closed_id = ?1",
            rusqlite::params![id, serde_json::to_string(&record).unwrap()],
        )
        .unwrap();
    }

    mutate(&mux, "closed.reopen", json!({}), "reopen-legacy");
    // Legacy behavior splits p3's 1/3 at saved ratio 0.5 -> [1/3, 1/3, 1/6, 1/6].
    assert_shares_eq(
        &screen_shares(&mux, "l", SplitDir::Right),
        &[1.0 / 3.0, 1.0 / 3.0, 1.0 / 6.0, 1.0 / 6.0],
        "legacy fallback",
    );
    mux.shutdown();

    // Unit validation of corrupt `chain` payloads (all rejected cleanly without panicking).
    let bad = [
        json!({"axis": "left", "share": 0.5, "index": 0, "cells": [{"panes": ["p1"], "share": 0.5}, {"panes": ["p2"], "share": 0.5}], "sibling_range": [1, 2]}),
        json!({"axis": "right", "share": 0.0, "index": 0, "cells": [{"panes": ["p1"], "share": 0.0}, {"panes": ["p2"], "share": 1.0}], "sibling_range": [1, 2]}),
        json!({"axis": "right", "share": 0.5, "index": 2, "cells": [{"panes": ["p1"], "share": 0.5}, {"panes": ["p2"], "share": 0.5}], "sibling_range": [0, 1]}),
        json!({"axis": "right", "share": 0.5, "index": 0, "cells": [{"panes": [], "share": 0.5}, {"panes": ["p2"], "share": 0.5}], "sibling_range": [1, 2]}),
        json!({"axis": "right", "share": 0.5, "index": 0, "cells": [{"panes": ["p1"], "share": 0.5}, {"panes": ["p1"], "share": 0.5}], "sibling_range": [1, 2]}),
        json!({"axis": "right", "share": 0.5, "index": 0, "cells": [{"panes": ["p1"], "share": 0.5}, {"panes": ["p2"], "share": 0.1}], "sibling_range": [1, 2]}),
        json!({"axis": "right", "share": 0.5, "index": 1, "cells": [{"panes": ["p1"], "share": 0.5}, {"panes": ["p2"], "share": 0.5}], "sibling_range": [0, 2]}),
        json!({"axis": "right", "share": 0.5, "index": 0, "cells": [{"panes": ["p1"], "share": 0.5}], "sibling_range": [0, 0]}),
    ];
    for payload in bad {
        assert!(PaneChain::from_json(&payload).is_none(), "must reject {payload}");
    }
}
