//! A checkpoint that will be refused for its terminal count is refused before the session's
//! snapshot is built, and the journal maintenance says so one time.
//!
//! A session of 15,000 workspaces with 9,000 parked terminals (2026-12-07): each maintenance
//! tick, every 30 s, logged `journal maintenance deferred: checkpoint contains more than 4096
//! terminals` and `slow journal maintenance: 1345 to 1513 ms (slowest checkpoint 1210 to 1323
//! ms)`. The capture built the public snapshot of the whole session (every workspace, screen,
//! pane, tab and terminal as a JSON value), counted the terminals in it, and threw it away.
//!
//! COUNT form (no clock): the snapshots a refused capture builds. It must be zero, in a small
//! session and in a large one. The count that refuses it is a floor of the snapshot's own count,
//! so no capture that the snapshot's count accepts is refused by it: in a seeded session the two
//! are equal, and a session under the limit still gets its checkpoint.
//!
//! This does not let a session over the limit seal its journal: that needs checkpoints that do
//! not list the terminals (the next change). It removes the work each tick threw away.
//!
//! The pair that runs by default is 60 and 826 workspaces with a limit of 3 terminals. The real
//! limit, 4,096, with 15,000 terminals runs by name:
//!
//! cargo test -p cmux-tui-core --lib -- checkpoint_count_first --ignored --nocapture

use std::cell::Cell;
use std::rc::Rc;

use super::workspace_close_cost::session;
use super::*;
use crate::journal_checkpoint::{listed_terminal_floor, set_max_checkpoint_terminals_for_test};
use crate::mux::resource_content::without_crosscheck;

/// Whether `capture` built a snapshot of the session, and what it returned.
pub(super) fn snapshot_built<R>(capture: impl FnOnce() -> R) -> (bool, R) {
    let built = Rc::new(Cell::new(false));
    let seen = built.clone();
    crate::resource_api::set_snapshot_before_projection_hook(move || seen.set(true));
    let result = capture();
    // The hook runs one time: a capture that built none leaves it for the next read of this
    // thread, which this takes.
    if !built.get() {
        let drain = Mux::new_for_test("checkpoint-count-first-drain", SurfaceOptions::default());
        let _ = crate::resource_api::public_session_snapshot(&drain);
        assert!(built.get(), "the hook counts a snapshot build");
        return (false, result);
    }
    (true, result)
}

fn refused_capture_builds_no_snapshot(workspaces: usize, limit: Option<usize>, said: &str) {
    let mux = without_crosscheck(|| session(workspaces));
    mux.stop_journal_maintenance();
    set_max_checkpoint_terminals_for_test(limit);
    let (built, result) = snapshot_built(|| {
        mux.create_journal_checkpoint("journal-maintenance", &format!("count_first_{workspaces}"))
    });
    set_max_checkpoint_terminals_for_test(None);
    let error = result.err().map(|error| format!("{error:#}")).unwrap_or_default();
    assert!(error.contains(said), "at {workspaces} terminals the capture said: {error:?}");
    assert!(
        !built,
        "at {workspaces} terminals the refused capture built the snapshot of the whole session"
    );
}

#[test]
fn a_refused_checkpoint_builds_no_snapshot_at_60_and_826_terminals() {
    for workspaces in [60, 826] {
        refused_capture_builds_no_snapshot(
            workspaces,
            Some(3),
            "checkpoint contains more than 3 terminals",
        );
    }
}

#[test]
#[ignore = "slow: builds a session of 15,000 workspaces; run by name with --ignored"]
fn a_refused_checkpoint_builds_no_snapshot_at_15000_terminals() {
    refused_capture_builds_no_snapshot(
        15_000,
        None,
        "checkpoint contains more than 4096 terminals",
    );
}

/// The count that refuses is the snapshot's own count in a seeded session, and a session at its
/// limit still gets its checkpoint (the count refuses nothing the snapshot's count accepts).
#[test]
fn the_count_before_the_snapshot_is_the_snapshots_count() {
    let mux = without_crosscheck(|| session(12));
    mux.stop_journal_maintenance();
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let listed = snapshot["terminals"].as_array().unwrap().len();
    assert_eq!(listed, 12, "setup: one terminal for each workspace");
    assert_eq!(listed_terminal_floor(&mux).unwrap(), listed);

    set_max_checkpoint_terminals_for_test(Some(listed));
    let (built, result) =
        snapshot_built(|| mux.create_journal_checkpoint("journal-maintenance", "at_the_limit"));
    set_max_checkpoint_terminals_for_test(None);
    let commit = result.unwrap_or_else(|error| panic!("a session at its limit: {error:#}"));
    assert!(built, "an accepted capture builds its snapshot");
    assert!(commit.checkpoint.source_sequence > 0);

    set_max_checkpoint_terminals_for_test(Some(listed - 1));
    let (built, result) =
        snapshot_built(|| mux.create_journal_checkpoint("journal-maintenance", "over_the_limit"));
    set_max_checkpoint_terminals_for_test(None);
    assert!(result.is_err() && !built, "one terminal over: refused with no snapshot");
}
