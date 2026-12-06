//! The terminal and project writers stop at rest (REGISTRY WAL, PR 1 part B).
//!
//! In a large session (826 workspaces, 798 terminals) a terminal that only
//! prints cost one registry commit per 5 s: `terminal.progress` was 11 % of
//! the journal rows at 3,922 bytes each (199 MB a day), and its lock site
//! (`mux/terminal_progress.rs`) took the workspace registry 4,692 times in
//! 2 h. A spinner, an OSC 9;4 progress value, a "last output" time and a
//! program status report that repeats its state are live facts for clients:
//! none of them is a durable change. `project.observe` committed a revision
//! and a journal row for an observation equal to the stored one.
//!
//! These tests run a real `Mux` on an on-disk registry and count, at the
//! registry: journal rows, resource revisions, WAL commits, WAL frame bytes
//! and file sizes. Counts, not times, so the result does not depend on the
//! machine. Arms: 1, 60 and 826 workspaces (the session size rule).

use serde_json::{Value, json};

use super::*;
use crate::mux::test_fixtures::at_rest_writers::{
    AfterSpan, TICK_MS, journal_rows, printing_terminals_at_rest_with, rows_added, written,
};

fn nothing_attached(_: &Arc<Mux>, _: &[Arc<Surface>]) -> AfterSpan {
    Box::new(|_: &Arc<Mux>| Vec::new())
}

/// `PRINTING_TERMINALS` terminals on a session of `workspaces` workspaces
/// print for `SIMULATED_MINUTES`. Nothing durable changes, so the registry
/// must not change. Then one real program status edge commits exactly once.
fn printing_terminals_at_rest(workspaces: usize) {
    printing_terminals_at_rest_with(workspaces, nothing_attached);
}

#[cfg(unix)]
#[test]
fn printing_terminals_at_rest_write_nothing_on_1_workspace() {
    printing_terminals_at_rest(1);
}

#[cfg(unix)]
#[test]
fn printing_terminals_at_rest_write_nothing_on_60_workspaces() {
    printing_terminals_at_rest(60);
}

#[cfg(unix)]
#[test]
fn printing_terminals_at_rest_write_nothing_on_826_workspaces() {
    printing_terminals_at_rest(826);
}

/// A journal hook is delivered every row its filter matches. While an
/// enabled hook's kinds match `terminal.progress`, each live fact of a
/// terminal is one row again (the rate before live facts left the journal);
/// a hook for other kinds changes nothing.
#[cfg(unix)]
#[test]
fn a_journal_hook_for_terminal_progress_keeps_a_row_for_each_live_fact() {
    let root = std::env::temp_dir()
        .join(format!("cmux-at-rest-progress-hook-{}", crate::workspace_registry::new_uuid_v4()));
    let mux = open_persistent_test_mux("at-rest-progress-hook", &root);
    mux.stop_journal_maintenance();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    surface.publish_pending_directory();
    surface.publish_pending_progress();
    assert!(
        mux.wait_for_terminal_publisher_for_test(Duration::from_secs(30)),
        "the terminal publisher did not drain"
    );
    let hook = |id: &str, kind: &str| crate::JournalHookManifest {
        hook_id: id.into(),
        manifest_version: 1,
        filter: crate::JournalHookFilter { kinds: vec![kind.into()], ..Default::default() },
        exec: crate::JournalHookExec {
            argv: vec!["/usr/bin/true".into()],
            timeout_ms: 1000,
            max_parallel: 1,
        },
        delivery: crate::JournalHookDeliveryPolicy {
            start: "tail".into(),
            retry: crate::JournalHookRetry { max_attempts: 1, backoff_ms: 0 },
        },
        permissions: vec!["journal.read".into()],
    };
    // Three live facts: the terminal prints and reports a new OSC 9;4 value,
    // one output step (5 s) apart.
    let start_ms = crate::workspace_registry::unix_epoch_ms().unwrap() + 60_000;
    let mut tick = 0_u64;
    let mut progress_rows = |mux: &Arc<Mux>| {
        let before = journal_rows(mux);
        for _ in 0..3 {
            tick += 1;
            let frame = format!("\x1b]9;4;1;{}\x07line {tick}\r\n", tick % 100);
            surface.apply_stream_output_for_test(frame.as_bytes()).unwrap();
            surface.note_output_at_for_test(start_ms + tick * TICK_MS);
            surface.publish_pending_state();
        }
        rows_added(mux, &before).get("terminal.progress").copied().unwrap_or(0)
    };
    assert_eq!(progress_rows(&mux), 0, "no journal hook: no row");
    mux.put_journal_hook(&hook("other_kinds", "agent.*"), "test", "progress-hook-1").unwrap();
    assert_eq!(progress_rows(&mux), 0, "a hook for other kinds: no row");
    mux.put_journal_hook(&hook("progress_kinds", "terminal.progress"), "test", "progress-hook-2")
        .unwrap();
    assert_eq!(
        progress_rows(&mux),
        3,
        "a journal hook for `terminal.progress` got no row for each live fact of a terminal"
    );
    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);
}

fn observation(last_used_ms: [u64; 3]) -> Value {
    json!([
        {"path": "/srv/cmux-at-rest/alpha", "last_used_ms": last_used_ms[0].to_string()},
        {"path": "/srv/cmux-at-rest/beta", "last_used_ms": last_used_ms[1].to_string()},
        {"path": "/srv/cmux-at-rest/gamma", "last_used_ms": last_used_ms[2].to_string()},
    ])
}

/// The app sends one complete `project.observe` per chat index change. An
/// observation equal to the stored projects is not a change: no revision, no
/// journal row, no WAL byte. One with a newer time is one commit.
#[cfg(unix)]
#[test]
fn an_equal_project_observation_writes_nothing() {
    let root = std::env::temp_dir()
        .join(format!("cmux-at-rest-projects-{}", crate::workspace_registry::new_uuid_v4()));
    let mux = open_persistent_test_mux("at-rest-projects", &root);
    mux.stop_journal_maintenance();
    let observe = |entries: &Value| {
        mux.state_project_observe(
            &WorkspaceMutation::daemon_local("at-rest-test"),
            "acpmux",
            entries,
            true,
        )
        .unwrap()
    };

    let before_first = written(&mux);
    let first = observe(&observation([1_000, 2_000, 3_000]));
    let after_first = written(&mux);
    assert_eq!(
        after_first.revision - before_first.revision,
        1,
        "the first observation is one commit: {first:?}"
    );

    let rows_before = journal_rows(&mux);
    for _ in 0..100 {
        let equal = observe(&observation([1_000, 2_000, 3_000]));
        assert_eq!(equal.result["changed"], json!([]), "an equal observation changed a project");
    }
    let after_equal = written(&mux);
    let added = rows_added(&mux, &rows_before);
    println!(
        "at_rest_writers: project.observe equal x100 journal_rows_added={added:?} revisions={} \
         wal_commits={} wal_frame_bytes={}",
        after_equal.revision - after_first.revision,
        after_equal.wal_commits - after_first.wal_commits,
        after_equal.wal_frame_bytes - after_first.wal_frame_bytes,
    );
    let mut failures = Vec::new();
    if after_equal != after_first || !added.is_empty() {
        failures.push(format!(
            "100 project observations equal to the stored projects wrote to the registry: \
             journal rows {added:?}, {} revisions, {} WAL commits, {} WAL frame bytes",
            after_equal.revision - after_first.revision,
            after_equal.wal_commits - after_first.wal_commits,
            after_equal.wal_frame_bytes - after_first.wal_frame_bytes,
        ));
    }

    // Positive control: a newer use of one project is one commit.
    let changed = observe(&observation([1_000, 2_000, 9_000]));
    let after_changed = written(&mux);
    if changed.result["changed"] != json!(["/srv/cmux-at-rest/gamma"])
        || after_changed.revision - after_equal.revision != 1
        || after_changed.journal_head - after_equal.journal_head != 1
        || after_changed.wal_commits == after_equal.wal_commits
    {
        failures.push(format!(
            "a changed observation must commit exactly once: result {}, before {after_equal:?}, \
             after {after_changed:?}",
            changed.result
        ));
    }

    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);
    assert!(failures.is_empty(), "{failures:#?}");
}
