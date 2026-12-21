//! `exit` typed in the only shell of the session's only workspace (an SSH machine's daemon,
//! which has no home workspace): the exit detach closes the workspace and announces it as
//! `TreeChanged`, then the session is `Empty`. A subscriber that stays connected (the Mac's
//! tree of that machine) must still get the `TreeChanged`: `Empty` used to drop every pending
//! event but exits and `WorkspaceClosed` deltas, so the Mac kept a dead workspace that it could
//! not close and whose terminal never restarted (feedback ssh-last-exit, 2026-12-21).

use super::*;

const HOST: &str = "000000000000400080000000000000a1";
const INCARNATION: &str = "100000000000400080000000000000a1";
const KEY: &str = "018f6e21-7b70-7e70-8000-0000000000a1";

fn kinds(events: &[MuxEvent]) -> Vec<&'static str> {
    events
        .iter()
        .filter_map(|event| match event {
            MuxEvent::SurfaceExited(..) => Some("exited"),
            MuxEvent::TreeChanged => Some("tree"),
            MuxEvent::TreeDelta(delta) if delta.kind == TreeDeltaKind::WorkspaceClosed => {
                Some("workspace-closed")
            }
            MuxEvent::Empty => Some("empty"),
            _ => None,
        })
        .collect()
}

#[test]
fn the_last_shell_exit_tells_a_connected_client_the_tree_changed_before_empty() {
    let mux = test_mux();
    mux.create_empty_workspace(Some("ssh".into()), Some(KEY.into()), None).unwrap();
    mux.seed_running_terminals_for_test(&[(HOST.into(), INCARNATION.into(), KEY.into())]).unwrap();
    let events = mux.subscribe();
    let terminal =
        mux.workspace_registry.lock().unwrap().terminal_resource_id(HOST).unwrap().unwrap();
    let exit = TerminalExit {
        outcome: crate::terminal_host_protocol::TerminalExitOutcome::Exit { code: 0 },
        exited_at_ms: 1_234,
    };
    assert!(mux.persist_terminal_exit_for_test(&terminal, &exit).unwrap());
    assert!(
        mux.with_state(|state| state.workspaces.is_empty()),
        "the exit of the only terminal closed the only workspace"
    );

    // Read after the whole exit, as a busy subscriber thread would: `Empty` is already queued.
    let seen = kinds(&events.try_iter().collect::<Vec<_>>());
    assert_eq!(seen.last(), Some(&"empty"), "the session emptied: {seen:?}");
    let empty = seen.len() - 1;
    assert!(
        seen[..empty].iter().any(|kind| matches!(*kind, "tree" | "workspace-closed")),
        "a connected client never learns the workspace closed: {seen:?}"
    );
    assert!(seen[..empty].contains(&"exited"), "the exit itself is delivered: {seen:?}");
}
