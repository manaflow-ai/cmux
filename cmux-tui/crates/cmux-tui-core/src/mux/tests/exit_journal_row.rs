//! One terminal's exit journals the change of its own workspace, not each live value of the
//! session.
//!
//! A session of 1,500 workspaces under tab churn (2026-12-08): each `terminal.exited` record
//! held 8,018 changes, 3.5 MB, with one subject-index row for each of them, and all but a few
//! were the values the exit before it had stated. The detach took the full projection (one read
//! of the whole stored topology and a walk of every workspace under the registry and the state
//! locks), and its commit kept each upsert, where a close drops the ones that the journal
//! states already. A `tab.close` waited behind each of those holds.
//!
//! Counted, not timed, at 4 and at 40 workspaces, for an exit that leaves its workspace 2 tabs
//! and then 1: the changes of the exit's record, the full projections and the workspaces walked
//! are the same at both sizes. The first exit of each session runs with the debug cross-check,
//! which fails the test when the scoped projection of the exit differs from the full one.
//!
//! An exit that CLOSES its workspace (`exit` typed in its only terminal) kept the full
//! projection after that: its record was small, its hold was not. It takes the walk of a
//! workspace close now (`resource_content/closed_workspace_projection.rs`), and costs what that
//! close costs: the rows of the closed workspace, the workspace that gets the focus, and one
//! workspace value for each workspace after the closed one. Counted the same way, for the last
//! workspace, for the workspace that has the focus, and for one with one workspace after it.
//!
//! A Close Tab on a workspace's only tab (`close-surface`, a `tab.close`) closes that workspace
//! in the same commit and kept the full projection too. It takes the same walk now, and is
//! counted the same way here, on its `tab.close` record.
//!
//! A close of several tabs at once (`close-tabs`, a `tabs.close`: Close Other Tabs, Close Tabs
//! to the Right, a close of several selected tabs) kept the full projection after both, whether
//! its workspace stayed or closed with its last tabs. It walks the workspaces it changed now,
//! and takes the walk of a workspace close when it empties one. Counted the same way here on
//! its `tabs.close` record, with the terminals of the closed tabs running on and ending.

use super::workspace_close_cost::session;
use super::*;
use crate::mux::resource_content::without_crosscheck;
use crate::walk_counters::walk_counts_for_test;

/// The host id of terminal `number` (`workspace_close_cost::session` gives workspace `index`
/// the terminal `index + 1`).
fn host(number: usize) -> String {
    format!("00000000000040008000{number:012x}")
}

/// [`session`] with two more running terminals in its third workspace, tabs of its one pane
/// (the second workspace has the focus): the exit of each of the two keeps the workspace.
/// Returns the session and the numbers of the two.
fn session_with_three_tabs_in_one_workspace(workspaces: usize) -> (Arc<Mux>, [usize; 2]) {
    let mux = session(workspaces);
    let key = mux.with_state(|state| state.workspaces[2].key.clone());
    let added = [workspaces + 1, workspaces + 2];
    let incarnation = |number: usize| format!("10000000000040008000{number:012x}");
    let terminals = added.map(|number| (host(number), incarnation(number), key.clone()));
    mux.seed_running_terminals_for_test(&terminals).unwrap();
    (mux, added)
}

/// What the exit of one terminal journaled and walked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Exit {
    /// The changes of its `terminal.exited` record.
    changes: usize,
    full_projections: u64,
    workspaces_projected: u64,
}

/// Ends terminal `number` of the session as its process ending does.
fn end_terminal(mux: &Arc<Mux>, number: usize) -> Exit {
    exit_record(mux, number).0
}

/// [`end_terminal`], with the changes of the exit's record.
fn exit_record(mux: &Arc<Mux>, number: usize) -> (Exit, Vec<Value>) {
    let host = host(number);
    let terminal =
        mux.workspace_registry.lock().unwrap().terminal_resource_id(&host).unwrap().unwrap();
    let exit = TerminalExit {
        outcome: crate::terminal_host_protocol::TerminalExitOutcome::Exit { code: 0 },
        exited_at_ms: 1_234,
    };
    let head = mux.session_journal_head().unwrap();
    let (full, walked) = (Mux::full_projections_for_test(), Mux::workspaces_projected_for_test());
    assert!(mux.persist_terminal_exit_for_test(&terminal, &exit).unwrap());
    let full_projections = Mux::full_projections_for_test() - full;
    let workspaces_projected = Mux::workspaces_projected_for_test() - walked;
    let records = mux.session_journal_after(head, 64).unwrap().records;
    let exited =
        records.iter().filter(|record| record.kind == "terminal.exited").collect::<Vec<_>>();
    assert_eq!(exited.len(), 1, "one exit record: {:?}", exited.len());
    let changes = exited[0].payload["changes"].as_array().unwrap();
    let states = |kind: &str, resource: &str| {
        changes.iter().any(|change| change["kind"] == kind && change["resource"] == resource)
    };
    assert!(states("upsert", "terminal"), "the record states the exited terminal: {changes:?}");
    assert!(states("delete", "tab"), "the record deletes the terminal's tab: {changes:?}");
    (Exit { changes: changes.len(), full_projections, workspaces_projected }, changes.clone())
}

/// What an exit, or a Close Tab, that closed its workspace journaled and walked; also what a
/// close of several tabs at once did, whether it closed a workspace or not.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ClosingExit {
    /// The changes of its `terminal.exited` (or `tab.close`, or `tabs.close`) record.
    changes: usize,
    /// The workspace values among them: a workspace that the record states again.
    workspace_upserts: usize,
    full_projections: u64,
    /// Reads of the whole stored topology.
    full_reads: u64,
    /// Workspaces whose row and public value the exit's walk stated.
    workspace_rows: u64,
}

/// Ends the only terminal of the workspace at `position` of the list, which closes that
/// workspace (`workspace_close_cost::session` gives the workspace whose key ends in `index`
/// the terminal `index + 1`).
fn end_only_terminal(mux: &Arc<Mux>, position: usize) -> ClosingExit {
    let (live, closed, number) = mux.with_state(|state| {
        let workspace = &state.workspaces[position];
        let index = workspace.key.rsplit('-').next().unwrap().parse::<usize>().unwrap();
        (state.workspaces.len(), workspace.public_id.to_string(), index + 1)
    });
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test();
    let workspace_rows = walk_counts_for_test().workspace_rows;
    let (exit, changes) = exit_record(mux, number);
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test() - full_reads;
    let workspace_rows = walk_counts_for_test().workspace_rows - workspace_rows;
    assert_eq!(
        mux.with_state(|state| state.workspaces.len()),
        live - 1,
        "the exit of a workspace's only terminal did not close that workspace"
    );
    let deleted = workspaces_of(&changes, "delete");
    assert_eq!(deleted, [closed], "the record deletes the closed workspace only");
    ClosingExit {
        changes: exit.changes,
        workspace_upserts: workspaces_of(&changes, "upsert").len(),
        full_projections: exit.full_projections,
        full_reads,
        workspace_rows,
    }
}

/// The ids of the workspaces that `changes` states with `kind` (`upsert` or `delete`).
fn workspaces_of(changes: &[Value], kind: &str) -> Vec<String> {
    changes
        .iter()
        .filter(|change| change["kind"] == kind && change["resource"] == "workspace")
        .map(|change| change["id"].as_str().unwrap_or_default().to_string())
        .collect()
}

/// Closes the only tab of the workspace at `position` of the list as the app's Close Tab does
/// (`close-surface`, a `tab.close`), which closes that workspace. Its terminal runs on.
fn close_only_tab(mux: &Arc<Mux>, position: usize) -> ClosingExit {
    let (live, closed, tab) = mux.with_state(|state| {
        let workspace = &state.workspaces[position];
        let pane = workspace.screens[0].active_pane;
        (state.workspaces.len(), workspace.public_id.to_string(), state.panes[&pane].tabs[0])
    });
    let head = mux.session_journal_head().unwrap();
    let full_projections = Mux::full_projections_for_test();
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test();
    let workspace_rows = walk_counts_for_test().workspace_rows;
    assert!(mux.close_surface(tab).unwrap(), "the tab is closed");
    let full_projections = Mux::full_projections_for_test() - full_projections;
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test() - full_reads;
    let workspace_rows = walk_counts_for_test().workspace_rows - workspace_rows;
    assert_eq!(
        mux.with_state(|state| state.workspaces.len()),
        live - 1,
        "the close of a workspace's only tab did not close that workspace"
    );
    let records = mux.session_journal_after(head, 64).unwrap().records;
    let closes = records.iter().filter(|record| record.kind == "tab.close").collect::<Vec<_>>();
    let kinds = records.iter().map(|record| record.kind.as_str()).collect::<Vec<_>>();
    assert_eq!(closes.len(), 1, "one tab.close record: {kinds:?}");
    let changes = closes[0].payload["changes"].as_array().unwrap();
    let deleted = workspaces_of(changes, "delete");
    assert_eq!(deleted, [closed], "the record deletes the closed workspace only");
    ClosingExit {
        changes: changes.len(),
        workspace_upserts: workspaces_of(changes, "upsert").len(),
        full_projections,
        full_reads,
        workspace_rows,
    }
}

/// Closes `tabs` in one `close-tabs` (a `tabs.close`), with the terminals of the tabs running
/// on or ending, and counts what the close journaled and walked. `closed` is the workspace that
/// the close leaves no tab and so closes; `None` for a close that keeps each workspace.
fn close_tabs_record(
    mux: &Arc<Mux>,
    tabs: Vec<SurfaceId>,
    end_terminals: bool,
    closed: Option<String>,
) -> ClosingExit {
    let live = mux.with_state(|state| state.workspaces.len());
    let head = mux.session_journal_head().unwrap();
    let full_projections = Mux::full_projections_for_test();
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test();
    let workspace_rows = walk_counts_for_test().workspace_rows;
    let mutation = WorkspaceMutation::daemon_local("close-tabs-cost");
    let outcome = mux.close_tabs(tabs.clone(), end_terminals, &mutation).unwrap();
    let full_projections = Mux::full_projections_for_test() - full_projections;
    let full_reads = WorkspaceRegistry::full_topology_reads_for_test() - full_reads;
    let workspace_rows = walk_counts_for_test().workspace_rows - workspace_rows;
    assert_eq!(outcome.closed(), tabs, "the close closed its tabs");
    let ended = if end_terminals { tabs.len() } else { 0 };
    assert_eq!(outcome.terminals().len(), ended, "the terminals that the close ended");
    assert_eq!(
        mux.with_state(|state| state.workspaces.len()),
        live - usize::from(closed.is_some()),
        "the workspaces that the close of several tabs closed"
    );
    let records = mux.session_journal_after(head, 64).unwrap().records;
    let closes = records.iter().filter(|record| record.kind == "tabs.close").collect::<Vec<_>>();
    let kinds = records.iter().map(|record| record.kind.as_str()).collect::<Vec<_>>();
    assert_eq!(closes.len(), 1, "one tabs.close record: {kinds:?}");
    let changes = closes[0].payload["changes"].as_array().unwrap();
    let deleted = workspaces_of(changes, "delete");
    let closed = closed.into_iter().collect::<Vec<_>>();
    assert_eq!(deleted, closed, "the record deletes the closed workspace only");
    ClosingExit {
        changes: changes.len(),
        workspace_upserts: workspaces_of(changes, "upsert").len(),
        full_projections,
        full_reads,
        workspace_rows,
    }
}

/// Closes two of the three tabs of the third workspace of a new session in one `close-tabs`
/// (Close Other Tabs on the tab that stays): the workspace keeps its first tab.
fn close_two_of_three_tabs(workspaces: usize, end_terminals: bool) -> ClosingExit {
    let (mux, _) = session_with_three_tabs_in_one_workspace(workspaces);
    let tabs = mux.with_state(|state| {
        let pane = state.workspaces[2].screens[0].active_pane;
        state.panes[&pane].tabs.to_vec()
    });
    assert_eq!(tabs.len(), 3, "the third workspace has three tabs");
    close_tabs_record(&mux, tabs[1..].to_vec(), end_terminals, None)
}

/// Gives the workspace at `position` of the list a second tab, then closes both of its tabs in
/// one `close-tabs`, which closes that workspace.
fn close_both_tabs_of(mux: &Arc<Mux>, position: usize, end_terminals: bool) -> ClosingExit {
    let (key, closed) = mux.with_state(|state| {
        let workspace = &state.workspaces[position];
        (workspace.key.clone(), workspace.public_id.to_string())
    });
    let index = key.rsplit('-').next().unwrap().parse::<usize>().unwrap();
    // A terminal number that no workspace of `session` has.
    let number = 100_000 + index;
    let second = (host(number), format!("10000000000040008000{number:012x}"), key);
    mux.seed_running_terminals_for_test(&[second]).unwrap();
    let tabs = mux.with_state(|state| {
        let pane = state.workspaces[position].screens[0].active_pane;
        state.panes[&pane].tabs.to_vec()
    });
    assert_eq!(tabs.len(), 2, "the workspace has two tabs");
    close_tabs_record(mux, tabs, end_terminals, Some(closed))
}

/// [`close_both_tabs_of`], the terminals of the two tabs running on (what the app sends).
fn close_both_tabs(mux: &Arc<Mux>, position: usize) -> ClosingExit {
    close_both_tabs_of(mux, position, false)
}

/// [`close_both_tabs_of`], the terminals of the two tabs ending in the same commit.
fn end_both_tabs(mux: &Arc<Mux>, position: usize) -> ClosingExit {
    close_both_tabs_of(mux, position, true)
}

/// Three exits that each close their workspace, in a new session: the last workspace (the
/// second one has the focus), the workspace that has the focus (`exit` typed in the workspace
/// a person looks at; the focus goes to the last workspace), and a workspace with one workspace
/// after it.
fn closing_exits(workspaces: usize) -> [ClosingExit; 3] {
    closing_changes(workspaces, end_only_terminal)
}

/// [`closing_exits`] for `close`, which closes the workspace at a position of the list: an
/// exit of its only terminal, or a Close Tab on its only tab.
fn closing_changes(
    workspaces: usize,
    close: fn(&Arc<Mux>, usize) -> ClosingExit,
) -> [ClosingExit; 3] {
    let mux = session(workspaces);
    let last = |mux: &Arc<Mux>| mux.with_state(|state| state.workspaces.len()) - 1;
    let plain = close(&mux, last(&mux));
    let position = last(&mux);
    mux.select_workspace(Some(position), None);
    assert_eq!(mux.with_state(|state| state.active_workspace), position, "the focus moved");
    let focused = close(&mux, position);
    let shifted = close(&mux, last(&mux) - 1);
    [plain, focused, shifted]
}

#[test]
fn an_exit_journals_and_walks_its_own_workspace_at_any_session_size() {
    let mut sizes = Vec::new();
    for workspaces in [4, 40] {
        let (mux, [first, second]) = session_with_three_tabs_in_one_workspace(workspaces);
        // One of the three tabs of the third workspace, with the debug cross-check: the scoped
        // projection of the exit is the full one.
        let checked = end_terminal(&mux, first);
        // Another of them, as a release daemon runs: only the exit's own projection is counted.
        let counted = without_crosscheck(|| end_terminal(&mux, second));
        assert_eq!(
            mux.with_state(|state| state.workspaces.len()),
            workspaces,
            "an exit that left its workspace a tab closed a workspace"
        );
        sizes.push((workspaces, checked.changes, counted));
    }
    let (small, large) = (sizes[0], sizes[1]);
    assert_eq!(
        (small.1, small.2),
        (large.1, large.2),
        "an exit's record or its walk grew with the session: {sizes:?}"
    );
    let counted = large.2;
    assert_eq!(counted.full_projections, 0, "an exit took the full projection: {sizes:?}");
    assert_eq!(counted.workspaces_projected, 1, "an exit walked other workspaces: {sizes:?}");
    // The exited terminal, its tab's delete, and the pane, the tabs and the screen it changed.
    assert!(large.1 <= 8 && counted.changes <= 8, "an exit's record is not its own: {sizes:?}");
}

#[test]
fn an_exit_that_closes_its_workspace_costs_a_workspace_close_at_any_session_size() {
    let mut sizes = Vec::new();
    for workspaces in [4, 40] {
        // With the debug cross-check: the scoped projection of each exit is the full one.
        let checked = closing_exits(workspaces);
        // As a release daemon runs: only the exit's own projection is counted.
        let counted = without_crosscheck(|| closing_exits(workspaces));
        eprintln!("exits that close their workspace at {workspaces} workspaces: {counted:?}");
        for (checked, counted) in checked.iter().zip(&counted) {
            assert_eq!(
                (checked.changes, checked.workspace_upserts),
                (counted.changes, counted.workspace_upserts),
                "an exit's record differs with the cross-check at {workspaces} workspaces"
            );
        }
        sizes.push((workspaces, counted));
    }
    let (small, large) = (sizes[0].1, sizes[1].1);
    assert_eq!(small, large, "an exit's record or its walk grew with the session: {sizes:?}");
    for exit in large {
        assert_eq!(exit.full_projections, 0, "an exit took the full projection: {sizes:?}");
        assert_eq!(exit.full_reads, 0, "an exit read the whole stored topology: {sizes:?}");
        // The exited terminal, the deletes of its tab, pane, screen and workspace, and the
        // values of the workspace that got the focus or moved one position.
        assert!(exit.changes <= 16, "an exit's record is not its own: {sizes:?}");
    }
    let [plain, focused, shifted] = large;
    // No other workspace changes with the last one; the focus changes one; a close before
    // the last workspace changes the position of the one after it.
    assert_eq!(
        (plain.workspace_upserts, focused.workspace_upserts, shifted.workspace_upserts),
        (0, 1, 1),
        "an exit's record states workspaces that it did not change: {sizes:?}"
    );
    assert_eq!(
        (plain.workspace_rows, focused.workspace_rows, shifted.workspace_rows),
        (0, 1, 1),
        "an exit's walk stated workspaces that it did not change: {sizes:?}"
    );
}

#[test]
fn a_close_tab_that_closes_its_workspace_costs_a_workspace_close_at_any_session_size() {
    let mut sizes = Vec::new();
    for workspaces in [4, 40] {
        // With the debug cross-check: the scoped projection of each close is the full one.
        let checked = closing_changes(workspaces, close_only_tab);
        // As a release daemon runs: only the close's own projection is counted.
        let counted = without_crosscheck(|| closing_changes(workspaces, close_only_tab));
        eprintln!("tab closes that close their workspace at {workspaces} workspaces: {counted:?}");
        for (checked, counted) in checked.iter().zip(&counted) {
            assert_eq!(
                (checked.changes, checked.workspace_upserts),
                (counted.changes, counted.workspace_upserts),
                "a close's record differs with the cross-check at {workspaces} workspaces"
            );
        }
        sizes.push((workspaces, counted));
    }
    let (small, large) = (sizes[0].1, sizes[1].1);
    assert_eq!(small, large, "a close's record or its walk grew with the session: {sizes:?}");
    for close in large {
        assert_eq!(close.full_projections, 0, "a close took the full projection: {sizes:?}");
        assert_eq!(close.full_reads, 0, "a close read the whole stored topology: {sizes:?}");
        // The deletes of the tab, its pane, its screen and its workspace, the terminal that
        // lost its view, and the values of the workspace that got the focus or moved one
        // position.
        assert!(close.changes <= 16, "a close's record is not its own: {sizes:?}");
    }
    let [plain, focused, shifted] = large;
    // As for an exit: no other workspace changes with the last one; the focus changes one; a
    // close before the last workspace changes the position of the one after it.
    assert_eq!(
        (plain.workspace_upserts, focused.workspace_upserts, shifted.workspace_upserts),
        (0, 1, 1),
        "a close's record states workspaces that it did not change: {sizes:?}"
    );
    assert_eq!(
        (plain.workspace_rows, focused.workspace_rows, shifted.workspace_rows),
        (0, 1, 1),
        "a close's walk stated workspaces that it did not change: {sizes:?}"
    );
}

#[test]
fn a_close_of_several_tabs_at_once_walks_its_own_workspace_at_any_session_size() {
    for end_terminals in [false, true] {
        let mut sizes = Vec::new();
        for workspaces in [4, 40] {
            // With the debug cross-check: the scoped projection of the close is the full one.
            let checked = close_two_of_three_tabs(workspaces, end_terminals);
            // As a release daemon runs: only the close's own projection is counted.
            let counted = without_crosscheck(|| close_two_of_three_tabs(workspaces, end_terminals));
            eprintln!(
                "a close of 2 of 3 tabs at {workspaces} workspaces, end_terminals \
                 {end_terminals}: {counted:?}"
            );
            assert_eq!(
                (checked.changes, checked.workspace_upserts),
                (counted.changes, counted.workspace_upserts),
                "a close's record differs with the cross-check at {workspaces} workspaces"
            );
            sizes.push((workspaces, counted));
        }
        let (small, large) = (sizes[0].1, sizes[1].1);
        assert_eq!(small, large, "a close's record or its walk grew with the session: {sizes:?}");
        assert_eq!(large.full_projections, 0, "a close took the full projection: {sizes:?}");
        assert_eq!(large.full_reads, 0, "a close read the whole stored topology: {sizes:?}");
        // The deletes of the two tabs, their two terminals, and the pane and the screen that
        // the tabs left.
        assert!(large.changes <= 16, "a close's record is not its own: {sizes:?}");
    }
}

/// A close of the workspace at one position of the list, with what its record and its walk cost.
type CloseAt = fn(&Arc<Mux>, usize) -> ClosingExit;

#[test]
fn a_close_of_every_tab_of_a_workspace_at_once_costs_a_workspace_close_at_any_session_size() {
    let arms: [(&str, CloseAt); 2] =
        [("the terminals run on", close_both_tabs), ("the terminals end", end_both_tabs)];
    for (arm, close) in arms {
        let mut sizes = Vec::new();
        for workspaces in [4, 40] {
            // With the debug cross-check: the scoped projection of each close is the full one.
            let checked = closing_changes(workspaces, close);
            // As a release daemon runs: only the close's own projection is counted.
            let counted = without_crosscheck(|| closing_changes(workspaces, close));
            eprintln!(
                "closes of both tabs of a workspace at {workspaces} workspaces, {arm}: \
                 {counted:?}"
            );
            for (checked, counted) in checked.iter().zip(&counted) {
                assert_eq!(
                    (checked.changes, checked.workspace_upserts),
                    (counted.changes, counted.workspace_upserts),
                    "a close's record differs with the cross-check at {workspaces} workspaces"
                );
            }
            sizes.push((workspaces, counted));
        }
        let (small, large) = (sizes[0].1, sizes[1].1);
        assert_eq!(small, large, "a close's record or its walk grew with the session: {sizes:?}");
        for close in large {
            assert_eq!(close.full_projections, 0, "a close took the full projection: {sizes:?}");
            assert_eq!(close.full_reads, 0, "a close read the whole stored topology: {sizes:?}");
            // The deletes of the two tabs, their pane, their screen and their workspace, the
            // two terminals, and the values of the workspace that got the focus or moved one
            // position.
            assert!(close.changes <= 20, "a close's record is not its own: {sizes:?}");
        }
        let [plain, focused, shifted] = large;
        // As for an exit: no other workspace changes with the last one; the focus changes one;
        // a close before the last workspace changes the position of the one after it.
        assert_eq!(
            (plain.workspace_upserts, focused.workspace_upserts, shifted.workspace_upserts),
            (0, 1, 1),
            "a close's record states workspaces that it did not change: {sizes:?}"
        );
        assert_eq!(
            (plain.workspace_rows, focused.workspace_rows, shifted.workspace_rows),
            (0, 1, 1),
            "a close's walk stated workspaces that it did not change: {sizes:?}"
        );
    }
}
