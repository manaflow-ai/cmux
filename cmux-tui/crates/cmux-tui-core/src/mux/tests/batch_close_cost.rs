//! One `close-tabs` (Cmd+W), `close-pane`, or `close-surface` keeping its workspace alive must
//! cost O(1) in a bigger session (60 vs 826 workspaces): zero full topology reads, zero full
//! projections, zero `SetWorkspaceOrder`/other-workspace upserts, flat decoration walks, and flat
//! SQLite rows written.
//!
//! Also verifies debug cross-check equivalence (0 mismatches, 0 fallbacks) for single-tab,
//! multi-tab, pane, surface, and cascaded-workspace closes, and proves that
//! `prepare_journal_checkpoint_payload` produces the exact same SHA-256 digest as canonical JSON.

use std::collections::BTreeMap;
use std::sync::Mutex;

use rusqlite::hooks::{Action, AuthAction, AuthContext, Authorization};
use serde_json::json;
use sha2::{Digest, Sha256};

use super::workspace_close_cost::session;
use super::*;
use crate::mux::resource_content::without_crosscheck;
use crate::mux::resource_topology::BatchCloseTarget;
use crate::walk_counters::walk_counts_for_test;

/// Tolerance for non-scaling SELECT variance (process-global sidebar doc cache; see
/// `workspace_close_cost::BACKGROUND_SELECTS`).
const BACKGROUND_SELECTS: u64 = 16;

#[derive(Debug, Clone, Default)]
struct SqlCounts {
    selects: u64,
    rows: BTreeMap<String, u64>,
}

impl SqlCounts {
    fn rows_written(&self) -> u64 {
        self.rows.values().sum()
    }
}

#[derive(Debug, Clone)]
struct OpCost {
    full_reads: u64,
    full_projections: u64,
    scope_fallbacks: u64,
    workspaces_projected: u64,
    decoration_walk: u64,
    index_rebuild: u64,
    workspace_upserts: u64,
    sql: SqlCounts,
}

fn counted(mux: &Arc<Mux>, request: impl FnOnce()) -> SqlCounts {
    let log = Arc::new(Mutex::new(SqlCounts::default()));
    let (selects, rows) = (log.clone(), log.clone());
    let caller = std::thread::current().id();
    mux.registry_connection
        .get()
        .authorizer(Some(move |context: AuthContext<'_>| {
            if std::thread::current().id() == caller && matches!(context.action, AuthAction::Select)
            {
                selects.lock().unwrap().selects += 1;
            }
            Authorization::Allow
        }))
        .unwrap();
    mux.registry_connection
        .get()
        .update_hook(Some(move |_: Action, _: &str, table: &str, _: i64| {
            if std::thread::current().id() == caller {
                *rows.lock().unwrap().rows.entry(table.to_owned()).or_default() += 1;
            }
        }))
        .unwrap();
    request();
    mux.registry_connection.get().authorizer(None::<fn(AuthContext<'_>) -> Authorization>).unwrap();
    mux.registry_connection.get().update_hook(None::<fn(Action, &str, &str, i64)>).unwrap();
    std::mem::take(&mut *log.lock().unwrap())
}

fn measure_op(mux: &Arc<Mux>, run: impl FnOnce()) -> OpCost {
    let revision = mux.with_state(|state| state.resource_revision);
    let reads_before = WorkspaceRegistry::full_topology_reads_for_test();
    let stats_before = mux.resource_projection_stats();
    let ws_before = Mux::workspaces_projected_for_test();
    let walks_before = walk_counts_for_test();
    let sql = counted(mux, || without_crosscheck(run));
    let walks_after = walk_counts_for_test();
    let stats_after = mux.resource_projection_stats();
    let mut workspace_upserts = 0;
    for batch in mux.resource_events_after(revision).unwrap().batches {
        for change in batch.changes.as_array().cloned().unwrap_or_default() {
            if change["resource"] == "workspace" && change["kind"] == "upsert" {
                workspace_upserts += 1;
            }
        }
    }
    OpCost {
        full_reads: WorkspaceRegistry::full_topology_reads_for_test() - reads_before,
        full_projections: stats_after.full_projections - stats_before.full_projections,
        scope_fallbacks: stats_after.scope_fallbacks - stats_before.scope_fallbacks,
        workspaces_projected: Mux::workspaces_projected_for_test() - ws_before,
        decoration_walk: walks_after.decoration_walk - walks_before.decoration_walk,
        index_rebuild: walks_after.index_rebuild - walks_before.index_rebuild,
        workspace_upserts,
        sql,
    }
}

/// Adds extra tabs and a split pane to workspace `ws_index` so `close-tabs`, `close-pane`, and
/// `close-surface` can each close an item while keeping the workspace alive.
fn add_tabs_and_split(mux: &Arc<Mux>, ws_index: usize) -> (SurfaceId, SurfaceId, PaneId) {
    let first_pane = mux.with_state(|state| {
        let screen = &state.workspaces[ws_index].screens[0];
        screen.root.pane_ids_vec()[0]
    });
    let extra_tab_for_close_tabs = without_crosscheck(|| {
        mux.new_tab_with_options(Some(first_pane), TerminalSpawnOptions::default(), Some((80, 24)))
            .unwrap()
            .id
    });
    let extra_tab_for_close_surface = without_crosscheck(|| {
        mux.new_tab_with_options(Some(first_pane), TerminalSpawnOptions::default(), Some((80, 24)))
            .unwrap()
            .id
    });
    let split_surface = without_crosscheck(|| {
        mux.split_with_options(
            first_pane,
            SplitDir::Right,
            TerminalSpawnOptions::default(),
            Some((80, 24)),
        )
        .unwrap()
        .id
    });
    let split_pane = mux.with_state(|state| state.pane_of(split_surface).unwrap());
    (extra_tab_for_close_tabs, extra_tab_for_close_surface, split_pane)
}

#[test]
fn close_tabs_pane_and_surface_cost_is_flat_at_60_vs_826_workspaces() {
    let run_arm = |workspaces: usize| {
        let mux = without_crosscheck(|| session(workspaces));
        let target_ws = workspaces / 2;
        let (tab_for_batch, tab_for_surface, pane_for_close) = add_tabs_and_split(&mux, target_ws);

        let close_tabs_cost = measure_op(&mux, || {
            let mutation =
                WorkspaceMutation::daemon(format!("close-tabs-cost-{workspaces}"), "cost-test")
                    .unwrap();
            mux.close_tabs(vec![tab_for_batch], true, &mutation).unwrap();
        });
        let close_pane_cost = measure_op(&mux, || {
            mux.close_container_ending_terminals_as(
                &Actor::Daemon,
                BatchCloseTarget::Pane(pane_for_close),
            )
            .unwrap();
        });
        let close_surface_cost = measure_op(&mux, || {
            assert!(mux.close_surface(tab_for_surface).unwrap());
        });
        (close_tabs_cost, close_pane_cost, close_surface_cost)
    };

    let (small_tabs, small_pane, small_surface) = run_arm(60);
    let (large_tabs, large_pane, large_surface) = run_arm(826);

    for (name, small, large) in [
        ("close-tabs", &small_tabs, &large_tabs),
        ("close-pane", &small_pane, &large_pane),
        ("close-surface", &small_surface, &large_surface),
    ] {
        assert_eq!(small.full_reads, 0, "{name} at 60 ran full topology reads");
        assert_eq!(large.full_reads, 0, "{name} at 826 ran full topology reads");
        assert_eq!(small.full_projections, 0, "{name} at 60 ran full projection");
        assert_eq!(large.full_projections, 0, "{name} at 826 ran full projection");
        assert_eq!(small.scope_fallbacks, 0, "{name} at 60 escaped scope");
        assert_eq!(large.scope_fallbacks, 0, "{name} at 826 escaped scope");
        assert!(
            small.index_rebuild <= 1,
            "{name} at 60 rebuilt more than 1 workspace: {}",
            small.index_rebuild
        );
        assert_eq!(
            large.index_rebuild, small.index_rebuild,
            "{name} index_rebuild grew with session: 60={} 826={}",
            small.index_rebuild, large.index_rebuild
        );
        assert_eq!(
            large.workspaces_projected, small.workspaces_projected,
            "{name} workspaces_projected grew with session: 60={} 826={}",
            small.workspaces_projected, large.workspaces_projected
        );
        assert_eq!(
            large.decoration_walk, small.decoration_walk,
            "{name} decoration_walk grew with session: 60={} 826={}",
            small.decoration_walk, large.decoration_walk
        );
        assert_eq!(
            large.workspace_upserts, small.workspace_upserts,
            "{name} workspace_upserts grew with session: 60={} 826={}",
            small.workspace_upserts, large.workspace_upserts
        );
        assert_eq!(
            large.sql.rows_written(),
            small.sql.rows_written(),
            "{name} rows written grew with session: 60={:?} 826={:?}",
            small.sql.rows,
            large.sql.rows
        );
        assert!(
            large.sql.selects <= small.sql.selects + BACKGROUND_SELECTS,
            "{name} SELECTs grew with session: 60={} 826={}",
            small.sql.selects,
            large.sql.selects
        );
    }
}

#[test]
fn scoped_batch_and_surface_closes_match_full_projection() {
    let mux = without_crosscheck(|| session(10));
    let (tab_for_batch, tab_for_surface, pane_for_close) = add_tabs_and_split(&mux, 4);
    let before = mux.resource_projection_stats();

    let mutation = WorkspaceMutation::daemon("crosscheck-tabs", "test").unwrap();
    mux.close_tabs(vec![tab_for_batch], true, &mutation).unwrap();

    mux.close_container_ending_terminals_as(&Actor::Daemon, BatchCloseTarget::Pane(pane_for_close))
        .unwrap();

    assert!(mux.close_surface(tab_for_surface).unwrap());

    // Cascaded workspace close via close-tabs emptying the last tab of workspace 7.
    let last_tab_of_ws7 = mux.with_state(|state| {
        let pane_id = state.workspaces[7].screens[0].root.pane_ids_vec()[0];
        state.panes.get(&pane_id).unwrap().tabs[0]
    });
    let mutation2 = WorkspaceMutation::daemon("crosscheck-cascade", "test").unwrap();
    mux.close_tabs(vec![last_tab_of_ws7], true, &mutation2).unwrap();

    // Incremental O(1) reindex must match a full `rebuild_split_screen_index` bit-for-bit.
    mux.with_state(|state| {
        let mut rebuilt = state.clone();
        Mux::rebuild_split_screen_index(&mut rebuilt);
        assert_eq!(state.split_screens, rebuilt.split_screens, "split_screens drifted after close");
        assert_eq!(
            state.resource_indexes.workspaces, rebuilt.resource_indexes.workspaces,
            "workspaces index drifted"
        );
        assert_eq!(
            state.resource_indexes.screens, rebuilt.resource_indexes.screens,
            "screens index drifted"
        );
        assert_eq!(
            state.resource_indexes.panes, rebuilt.resource_indexes.panes,
            "panes index drifted"
        );
        assert_eq!(
            state.resource_indexes.splits, rebuilt.resource_indexes.splits,
            "splits index drifted"
        );
        assert_eq!(
            state.resource_indexes.tabs, rebuilt.resource_indexes.tabs,
            "tabs index drifted"
        );
    });

    let after = mux.resource_projection_stats();
    assert_eq!(after.crosscheck_mismatches, 0, "scoped close differed from full projection");
    assert_eq!(after.scope_fallbacks, before.scope_fallbacks, "scoped close fell back");
    if cfg!(debug_assertions) {
        assert_eq!(
            after.crosschecks - before.crosschecks,
            4,
            "all 4 closes must run scoped cross-checks"
        );
    }
}

#[test]
fn prepared_journal_checkpoint_digest_matches_canonical_json() {
    let state = json!({
        "z_key": [1, true, null, {"b": "two", "a": "one"}],
        "a_key": "value",
    });
    let blobs = Vec::new();
    let prepared = WorkspaceRegistry::prepare_journal_checkpoint_payload(42, 1, &state, &blobs)
        .expect("prepare checkpoint");

    let expected_input = json!({
        "source_sequence": "42",
        "reducer_version": 1,
        "state": state,
        "content_refs": Vec::<crate::JournalContentRef>::new(),
    });
    let expected_canonical = crate::workspace_registry::canonical_json(&expected_input).unwrap();
    let expected_digest = Sha256::digest(expected_canonical.as_bytes());
    assert_eq!(prepared.digest.as_slice(), expected_digest.as_slice());
    assert_eq!(prepared.state_json, crate::workspace_registry::canonical_json(&state).unwrap());
}

#[test]
fn closing_second_view_of_multiview_terminal_updates_public_tab_ids_under_crosscheck() {
    let mux = without_crosscheck(|| session(6));
    let (first_pane, source_surface, terminal_id) = mux.with_state(|state| {
        let pane = state.workspaces[2].screens[0].root.pane_ids_vec()[0];
        let surface_id = state.panes.get(&pane).unwrap().tabs[0];
        let surface = state.surfaces.get(&surface_id).unwrap();
        (pane, surface_id, surface.terminal_public_id().cloned().unwrap())
    });

    // Case 1: Project a 2nd view of `terminal_id` into the SAME pane at position 1, leaving
    // position 0 active & unchanged when position 1 closes.
    mux.resource_project_terminal_selected(
        crate::ResourceSelectors {
            terminal: Some(terminal_id.to_string()),
            ..Mux::ordinary_resource_selectors()
        },
        mux.ordinary_pane_selectors(first_pane).unwrap(),
        usize::MAX,
        None,
        None,
        &WorkspaceMutation::daemon_local("mv-same-pane-project"),
    )
    .unwrap();
    let same_pane_second_view = mux.with_state(|state| {
        let pane = state.panes.get(&first_pane).unwrap();
        assert_eq!(pane.tabs.len(), 2);
        pane.tabs[1]
    });
    // Ensure tab 0 is active so closing tab 1 leaves tab 0 completely unchanged.
    mux.state.lock().unwrap().panes.get_mut(&first_pane).unwrap().active_tab = 0;
    let before = mux.resource_projection_stats();
    let close_same_pane = WorkspaceMutation::daemon("mv-close-same-pane", "test").unwrap();
    mux.close_tabs(vec![same_pane_second_view], true, &close_same_pane).unwrap();

    // Case 2: Split a sibling pane in the same workspace and project a 2nd view of `terminal_id`
    // into the sibling pane, then close it while `first_pane`'s tab 0 remains unchanged.
    let split_surface = without_crosscheck(|| {
        mux.split_with_options(
            first_pane,
            SplitDir::Right,
            TerminalSpawnOptions::default(),
            Some((80, 24)),
        )
        .unwrap()
        .id
    });
    let sibling_pane = mux.with_state(|state| state.pane_of(split_surface).unwrap());
    mux.resource_project_terminal_selected(
        crate::ResourceSelectors {
            terminal: Some(terminal_id.to_string()),
            ..Mux::ordinary_resource_selectors()
        },
        mux.ordinary_pane_selectors(sibling_pane).unwrap(),
        usize::MAX,
        None,
        None,
        &WorkspaceMutation::daemon_local("mv-sibling-pane-project"),
    )
    .unwrap();
    let sibling_second_view = mux.with_state(|state| {
        state
            .placements_of_content(&ContentPublicId::Terminal(terminal_id.clone()))
            .iter()
            .copied()
            .find(|slot| *slot != source_surface)
            .expect("projected sibling view")
    });
    let close_sibling = WorkspaceMutation::daemon("mv-close-sibling-pane", "test").unwrap();
    mux.close_tabs(vec![sibling_second_view], true, &close_sibling).unwrap();

    let after = mux.resource_projection_stats();
    assert_eq!(
        after.crosscheck_mismatches, 0,
        "closing 2nd view of multi-view terminal diverged from full projection"
    );
    assert_eq!(after.scope_fallbacks, before.scope_fallbacks);
    // Verify the surviving terminal's journaled public `tab_ids` contains only `source_surface`.
    let expected_tab_id = mux.with_state(|state| {
        state.resource_indexes.tab_ids.get(&source_surface).unwrap().to_string()
    });
    let mut registry = mux.workspace_registry.lock().unwrap();
    let stored_value = registry
        .stated_topology_value_for_test("terminal", terminal_id.as_str())
        .flatten()
        .expect("terminal stated in journal fold");
    assert_eq!(stored_value["tab_ids"], json!([expected_tab_id]));
}
