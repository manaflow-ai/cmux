//! One `close-tabs` (Cmd+W), `close-pane`, or `close-surface` keeping its workspace alive must
//! cost O(1) in a bigger session (60 vs 826 workspaces): zero full topology reads, zero full
//! projections, zero `SetWorkspaceOrder`/other-workspace upserts, flat decoration walks, and flat
//! SQLite rows written.
//!
//! Also verifies debug cross-check equivalence (0 mismatches, 0 fallbacks) for single-tab,
//! multi-tab, pane, surface, and cascaded-workspace closes, and proves that
//! `prepare_journal_checkpoint_payload` produces the exact same SHA-256 digest as canonical JSON.

use std::collections::{BTreeMap, HashSet};
use std::sync::Mutex;

use rusqlite::hooks::{Action, AuthAction, AuthContext, Authorization};
use serde_json::json;
use sha2::{Digest, Sha256};

use super::workspace_close_cost::{file_session_for_bench, session};
use super::*;
use crate::mux::resource_content::without_crosscheck;
use crate::mux::resource_topology::BatchCloseTarget;
use crate::resource::{ContentPublicId, ResourceOperation, TerminalPublicId};
use crate::walk_counters::walk_counts_for_test;
use crate::workspace_registry::{
    SessionJournalReader, new_uuid_v4,
    session_journal::{MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES, journal_record_for_archive},
};

/// Verifies every incremental split, topology, reverse-lookup, placement, and
/// unplaced-terminal index in `state` matches a full `rebuild_split_screen_index`
/// bit-for-bit, and checks the `unplaced_catalog_terminals` ground-truth invariant.
fn assert_indexes_match_rebuild(state: &State, label: &str) {
    let mut rebuilt = state.clone();
    Mux::rebuild_split_screen_index(&mut rebuilt);
    let (live, built) = (&state.resource_indexes, &rebuilt.resource_indexes);
    assert_eq!(state.split_screens, rebuilt.split_screens, "{label}: split_screens drifted");
    assert_eq!(live.workspaces, built.workspaces, "{label}: workspaces drifted");
    assert_eq!(live.workspace_ids, built.workspace_ids, "{label}: workspace_ids drifted");
    assert_eq!(live.screens, built.screens, "{label}: screens drifted");
    assert_eq!(live.screen_ids, built.screen_ids, "{label}: screen_ids drifted");
    assert_eq!(live.screen_workspace, built.screen_workspace, "{label}: screen_workspace drifted");
    assert_eq!(live.panes, built.panes, "{label}: panes drifted");
    assert_eq!(live.pane_ids, built.pane_ids, "{label}: pane_ids drifted");
    assert_eq!(live.pane_screen, built.pane_screen, "{label}: pane_screen drifted");
    assert_eq!(live.splits, built.splits, "{label}: splits drifted");
    assert_eq!(live.split_ids, built.split_ids, "{label}: split_ids drifted");
    assert_eq!(live.tabs, built.tabs, "{label}: tabs drifted");
    assert_eq!(live.tab_ids, built.tab_ids, "{label}: tab_ids drifted");
    assert_eq!(live.tab_pane, built.tab_pane, "{label}: tab_pane drifted");
    assert_eq!(live.content_ids, built.content_ids, "{label}: content_ids drifted");
    let sorted_placements = |map: &HashMap<ContentPublicId, Vec<SurfaceId>>| {
        map.iter()
            .map(|(k, v)| {
                let mut slots = v.clone();
                slots.sort_unstable();
                (k.clone(), slots)
            })
            .collect::<HashMap<_, _>>()
    };
    assert_eq!(
        sorted_placements(&live.content_placements),
        sorted_placements(&built.content_placements),
        "{label}: content_placements drifted"
    );
    assert_eq!(
        live.unplaced_catalog_terminals, built.unplaced_catalog_terminals,
        "{label}: unplaced_catalog_terminals drifted from rebuild"
    );
    let expected_unplaced: HashSet<TerminalPublicId> = state
        .terminal_catalog
        .keys()
        .filter(|id| {
            state.placements_of_content(&ContentPublicId::Terminal((*id).clone())).is_empty()
        })
        .cloned()
        .collect();
    assert_eq!(
        live.unplaced_catalog_terminals, expected_unplaced,
        "{label}: unplaced_catalog_terminals drifted from catalog ground truth"
    );
}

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
    mux.with_state(|state| assert_indexes_match_rebuild(state, "after scoped closes"));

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

#[test]
fn bulk_closing_1000_workspaces_stays_linear_and_caps_archives() {
    use crate::state::layout_bulk::{BulkLevel, BulkRequest, BulkSelector, BulkVerb};
    use crate::workspace_registry::terminal_archive_store::MAX_ARCHIVES;

    const TOTAL: usize = 1_020;
    const KEEP: usize = 20;
    let mux = without_crosscheck(|| session(TOTAL));
    let closing_ids: Vec<String> = mux.with_state(|state| {
        state.workspaces[KEEP..].iter().map(|ws| ws.public_id.to_string()).collect()
    });
    let closing_terminals: Vec<String> = mux.with_state(|state| {
        state.workspaces[KEEP..]
            .iter()
            .map(|ws| {
                let pane = ws.screens[0].root.pane_ids_vec()[0];
                let surface = state.panes[&pane].tabs[0];
                state.surfaces[&surface].terminal_public_id().unwrap().to_string()
            })
            .collect()
    });
    assert_eq!(closing_ids.len(), TOTAL - KEEP);

    let request = BulkRequest {
        verb: BulkVerb::Close,
        level: BulkLevel::Workspace,
        selector: BulkSelector::Selection,
        anchor: None,
        ids: Some(closing_ids),
        include_pinned: false,
        end_terminals: true,
    };
    let mutation = WorkspaceMutation::daemon("bulk-close-1000", "cost-test").unwrap();
    let walks_before = walk_counts_for_test();
    let workspace_kind_reads = Arc::new(AtomicU64::new(0));
    let kind_reads_hook = workspace_kind_reads.clone();
    let caller = std::thread::current().id();
    mux.registry_connection
        .get()
        .authorizer(Some(move |context: AuthContext<'_>| {
            if std::thread::current().id() == caller
                && matches!(context.action, AuthAction::Read { table_name: "workspace_kind", .. })
            {
                kind_reads_hook.fetch_add(1, Ordering::Relaxed);
            }
            Authorization::Allow
        }))
        .unwrap();
    let commit = without_crosscheck(|| {
        mux.state_layout_bulk(&mutation, &Mux::ordinary_resource_selectors(), &request).unwrap()
    });
    mux.registry_connection.get().authorizer(None::<fn(AuthContext<'_>) -> Authorization>).unwrap();
    let walks_after = walk_counts_for_test();

    assert_eq!(commit.result["workspace_ids"].as_array().unwrap().len(), TOTAL - KEEP);
    mux.with_state(|state| {
        assert_eq!(state.workspaces.len(), KEEP);
        assert_indexes_match_rebuild(state, "after 1000-workspace bulk close");
    });

    // Bulk close runs at most 1 pre-emptied rebuild (`2 * TOTAL`, counting both `split_screens`
    // and `rebuild_resource_indexes`) + 1 post-emptied rebuild (`2 * KEEP`) + projection's
    // `rebuild_resource_indexes` (`KEEP`), instead of O(R * W) (~1,000,000 workspace visits).
    let index_rebuilds = walks_after.index_rebuild - walks_before.index_rebuild;
    assert!(
        index_rebuilds <= (TOTAL * 2 + KEEP * 4) as u64,
        "bulk close index rebuilds scaled super-linearly: {index_rebuilds}"
    );
    // Home workspace check must NOT run 2R (2,000+) queries against `workspace_kind`.
    let kind_reads = workspace_kind_reads.load(Ordering::Relaxed);
    assert!(
        kind_reads <= 64,
        "bulk close queried workspace_kind per workspace instead of once: {kind_reads}"
    );

    // Terminal archives must be capped at the newest `MAX_ARCHIVES` (100) terminals.
    let stored_count: i64 = mux
        .registry_connection
        .get()
        .query_row("SELECT COUNT(*) FROM terminal_archives", [], |row| row.get(0))
        .unwrap();
    assert_eq!(stored_count as usize, MAX_ARCHIVES);
    let registry = mux.workspace_registry.lock().unwrap();
    assert!(
        registry.terminal_archive(&closing_terminals[0]).unwrap().is_none(),
        "oldest bulk-closed terminal should not be archived past MAX_ARCHIVES"
    );
    assert!(
        registry.terminal_archive(closing_terminals.last().unwrap()).unwrap().is_some(),
        "newest bulk-closed terminal must be archived"
    );
}

#[test]
fn resource_workspace_close_uses_scoped_projection_and_tracks_unplaced_terminals() {
    let mux = without_crosscheck(|| session(12));
    mux.with_state(|state| {
        assert!(state.resource_indexes.unplaced_catalog_terminals.is_empty());
        assert_indexes_match_rebuild(state, "initial session");
    });

    let ws_info = |ws_index: usize| {
        mux.with_state(|state| {
            let ws = &state.workspaces[ws_index];
            let pane = ws.screens[0].root.pane_ids_vec()[0];
            let surface = state.panes[&pane].tabs[0];
            let terminal = state.surfaces[&surface].terminal_public_id().cloned().unwrap();
            (ws.public_id.clone(), terminal)
        })
    };

    // Close ws5 with crosscheck off so `full_reads` measures only the production path.
    let (ws5_pub, term5) = ws_info(5);
    let stats_before = mux.resource_projection_stats();
    let reads_before = WorkspaceRegistry::full_topology_reads_for_test();
    let walks_before = walk_counts_for_test();
    let mutation = WorkspaceMutation::daemon("resource-ws-close-5", "test").unwrap();
    without_crosscheck(|| {
        mux.resource_topology_operation(
            ResourceOperation::WorkspaceClose,
            crate::ResourceSelectors {
                workspace: Some(ws5_pub.to_string()),
                ..Mux::ordinary_resource_selectors()
            },
            Map::new(),
            None,
            &mutation,
        )
        .unwrap();
    });
    let stats_after = mux.resource_projection_stats();
    let reads_after = WorkspaceRegistry::full_topology_reads_for_test();
    let walks_after = walk_counts_for_test();

    assert_eq!(
        stats_after.full_projections - stats_before.full_projections,
        0,
        "ResourceOperation::WorkspaceClose must use scoped projection, not full projection"
    );
    assert_eq!(
        reads_after - reads_before,
        0,
        "ResourceOperation::WorkspaceClose must not perform a full topology read"
    );
    assert_eq!(stats_after.scope_fallbacks, stats_before.scope_fallbacks);
    assert_eq!(walks_after.index_rebuild - walks_before.index_rebuild, 0);

    // `WorkspaceClose` keeps the terminal catalog owner alive without a view:
    // `unplaced_catalog_terminals` must track it incrementally in O(1).
    mux.with_state(|state| {
        assert!(state.resource_indexes.unplaced_catalog_terminals.contains(&term5));
        assert_indexes_match_rebuild(state, "after ResourceOperation::WorkspaceClose");
    });

    // Re-projecting `term5` into a surviving pane must clear it from `unplaced_catalog_terminals`.
    let target_pane = mux.with_state(|state| state.workspaces[2].screens[0].root.pane_ids_vec()[0]);
    mux.resource_project_terminal_selected(
        crate::ResourceSelectors {
            terminal: Some(term5.to_string()),
            ..Mux::ordinary_resource_selectors()
        },
        mux.ordinary_pane_selectors(target_pane).unwrap(),
        usize::MAX,
        None,
        None,
        &WorkspaceMutation::daemon_local("reproject-term5"),
    )
    .unwrap();
    mux.with_state(|state| {
        assert!(!state.resource_indexes.unplaced_catalog_terminals.contains(&term5));
        assert_indexes_match_rebuild(state, "after terminal.project");
    });

    // Close another workspace WITH crosscheck enabled to verify scoped projection matches full
    // projection bit-for-bit, then explicitly close its unplaced terminal.
    let (ws6_pub, term6) = ws_info(6);
    let cc_before = mux.resource_projection_stats();
    let mutation6 = WorkspaceMutation::daemon("resource-ws-close-6", "test").unwrap();
    mux.resource_topology_operation(
        ResourceOperation::WorkspaceClose,
        crate::ResourceSelectors {
            workspace: Some(ws6_pub.to_string()),
            ..Mux::ordinary_resource_selectors()
        },
        Map::new(),
        None,
        &mutation6,
    )
    .unwrap();
    let cc_after = mux.resource_projection_stats();
    assert_eq!(cc_after.full_projections, cc_before.full_projections);
    assert_eq!(cc_after.scope_fallbacks, cc_before.scope_fallbacks);
    assert_eq!(cc_after.crosscheck_mismatches, 0);
    if cfg!(debug_assertions) {
        assert_eq!(cc_after.crosschecks - cc_before.crosschecks, 1);
    }
    mux.with_state(|state| {
        assert!(state.resource_indexes.unplaced_catalog_terminals.contains(&term6));
        assert_indexes_match_rebuild(state, "after second WorkspaceClose");
    });

    let host6 = mux.workspace_registry.lock().unwrap().terminal_host_id(&term6).unwrap().unwrap();
    let close_term6 = WorkspaceMutation::daemon("resource-term-close-6", "test").unwrap();
    mux.commit_legacy_terminal_close(
        &host6,
        None,
        None,
        None,
        &close_term6,
        crate::mux::TerminalCloseGuard::None,
    )
    .unwrap()
    .expect("terminal close committed");
    mux.with_state(|state| {
        assert!(!state.resource_indexes.unplaced_catalog_terminals.contains(&term6));
        assert!(state.resource_indexes.unplaced_catalog_terminals.is_empty());
        assert_indexes_match_rebuild(state, "after TerminalClose");
    });
}

#[test]
fn terminal_close_with_unindexed_fallback_view_rebuilds_indexes_and_screens() {
    let mux = without_crosscheck(|| session(6));
    let (target_ws_pane, target_surface, terminal_id) = mux.with_state(|state| {
        let pane = state.workspaces[3].screens[0].root.pane_ids_vec()[0];
        let surface = state.panes[&pane].tabs[0];
        let terminal = state.surfaces[&surface].terminal_public_id().cloned().unwrap();
        (pane, surface, terminal)
    });
    // Add a sibling tab in the same workspace and split a pane so `split_screens` has live entries.
    let split_surface = without_crosscheck(|| {
        mux.split_with_options(
            target_ws_pane,
            SplitDir::Right,
            TerminalSpawnOptions::default(),
            Some((80, 24)),
        )
        .unwrap()
        .id
    });
    assert_ne!(split_surface, target_surface);
    // Simulate a missing `content_placements` entry for `terminal_id` so detach must discover
    // `target_surface` through the `terminal_runtime_id` fallback scan.
    mux.state
        .lock()
        .unwrap()
        .resource_indexes
        .content_placements
        .remove(&ContentPublicId::Terminal(terminal_id.clone()));

    let host_id =
        mux.workspace_registry.lock().unwrap().terminal_host_id(&terminal_id).unwrap().unwrap();
    let mutation = WorkspaceMutation::daemon("fallback-terminal-close", "test").unwrap();
    mux.commit_legacy_terminal_close(
        &host_id,
        None,
        None,
        None,
        &mutation,
        crate::mux::TerminalCloseGuard::None,
    )
    .unwrap()
    .expect("terminal close committed");

    mux.with_state(|state| {
        assert!(state.pane_of(target_surface).is_none(), "fallback view must be detached");
        assert!(!state.terminal_catalog.contains_key(&terminal_id));
        assert_indexes_match_rebuild(state, "after TerminalClose with fallback view");
    });
}

#[test]
fn bulk_workspace_close_journal_record_fits_and_seals_within_segment_limit() {
    use crate::state::layout_bulk::{
        BulkLevel, BulkRequest, BulkSelector, BulkVerb, MAX_BULK_WORKSPACE_TABS,
    };

    assert_eq!(MAX_BULK_WORKSPACE_TABS, 8_192);
    let root = std::env::temp_dir().join(format!("cmux-bulk-seal-{}", new_uuid_v4()));
    const TOTAL: usize = 1_020;
    const CLOSED: usize = 1_000;
    let mux = file_session_for_bench(&root, TOTAL);
    mux.stop_journal_maintenance();

    let closing_ids: Vec<String> = mux.with_state(|state| {
        state.workspaces[TOTAL - CLOSED..].iter().map(|ws| ws.public_id.to_string()).collect()
    });
    let seq_before = mux.workspace_registry.lock().unwrap().session_journal_head().unwrap();

    let request = BulkRequest {
        verb: BulkVerb::Close,
        level: BulkLevel::Workspace,
        selector: BulkSelector::Selection,
        anchor: None,
        ids: Some(closing_ids),
        include_pinned: false,
        end_terminals: true,
    };
    let mutation = WorkspaceMutation::daemon("bulk-close-seal-test", "seal-test").unwrap();
    let commit = without_crosscheck(|| {
        mux.state_layout_bulk(&mutation, &Mux::ordinary_resource_selectors(), &request).unwrap()
    });
    assert_eq!(commit.result["workspace_ids"].as_array().unwrap().len(), CLOSED);

    // Measure the exact serialized archive size of the committed `layout.bulk` journal record
    // and verify that both this commit and a max-budget (`MAX_BULK_WORKSPACE_TABS`, worst-case
    // 1 tab/workspace) commit fit strictly below `MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES`.
    let db_path = mux.workspace_registry.lock().unwrap().session_journal_database_path().unwrap();
    let reader = SessionJournalReader::open(&db_path).unwrap();
    let page = reader.after(seq_before, 1024).unwrap();
    assert!(!page.records.is_empty(), "bulk close must append journal record(s)");
    let mut largest_record_bytes = 0usize;
    for record in &page.records {
        let archived = journal_record_for_archive(record);
        let bytes = serde_json::to_vec(&archived).unwrap();
        assert!(
            bytes.len().saturating_add(2) <= MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES,
            "journal record {} ({} bytes) exceeds MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES ({})",
            record.sequence,
            bytes.len(),
            MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES
        );
        largest_record_bytes = largest_record_bytes.max(bytes.len());
    }
    let projected_max_budget_bytes =
        largest_record_bytes.saturating_mul(MAX_BULK_WORKSPACE_TABS) / CLOSED;
    assert!(
        projected_max_budget_bytes.saturating_add(2) <= MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES,
        "worst-case 1-tab/workspace record at MAX_BULK_WORKSPACE_TABS ({MAX_BULK_WORKSPACE_TABS}) \
         would serialize to ~{projected_max_budget_bytes} bytes (1000-ws record was \
         {largest_record_bytes} bytes), exceeding MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES \
         ({MAX_JOURNAL_SEGMENT_UNCOMPRESSED_BYTES})"
    );

    // Checkpoint and seal through the bulk close via the real `JournalSegmentSealPlan::prepare`.
    let checkpoint = mux.create_journal_checkpoint("client_test", "bulk-seal-checkpoint").unwrap();
    let seal = mux
        .seal_journal_segments(
            checkpoint.checkpoint.source_sequence,
            "client_test",
            "bulk-seal-segment",
        )
        .unwrap();
    assert!(!seal.segments.is_empty(), "journal segment seal must produce >= 1 segment");
    let _ = std::fs::remove_dir_all(&root);
}
