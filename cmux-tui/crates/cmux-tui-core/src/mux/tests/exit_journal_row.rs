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

use super::workspace_close_cost::session;
use super::*;
use crate::mux::resource_content::without_crosscheck;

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
    Exit { changes: changes.len(), full_projections, workspaces_projected }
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
