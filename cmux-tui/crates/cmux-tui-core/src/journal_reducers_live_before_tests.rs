//! The roster keeps each terminal's last live state past its end
//! ([`AgentRoster::live_before`]): a crash that kills a terminal ends its
//! agent session too (`SessionEnd`, reason `other`), and the respawn must
//! still tell an agent at work from one left finished hours before
//! (Lawrence, 2026-12-07).

use serde_json::json;

use super::*;

const TERMINAL: &str = "term_00000000000000000000000000000e07";

fn hook(roster: &mut AgentRoster, sequence: u64, at_ms: u64, native_event: &str) {
    let mut ingress = crate::agent_hook_journal_ingress(
        "claude",
        native_event,
        Some(TERMINAL),
        json!({"session_id": "claude-session-1"}),
    )
    .unwrap();
    crate::agent_hooks::stamp_agent_hook_observed_at(&mut ingress, at_ms);
    roster.apply(&RosterEvent {
        producer_id: &ingress.producer_id,
        kind: &ingress.kind,
        subjects: &ingress.subjects,
        payload: &ingress.payload,
        sequence,
        committed_at_ms: at_ms,
    });
}

#[test]
fn the_last_live_state_outlives_the_session_end_a_crash_causes() {
    let mut roster = AgentRoster::default();
    hook(&mut roster, 1, 10_000, "SessionStart");
    hook(&mut roster, 2, 11_000, "UserPromptSubmit");
    hook(&mut roster, 3, 20_000, "Stop");
    // The kill ends the session: the live row is gone.
    hook(&mut roster, 4, 5_000_000, "SessionEnd");
    assert!(!roster.entries.get(TERMINAL).is_some_and(|entry| entry.state != "done"));
    let before = roster.live_before(TERMINAL, 5_000_000).expect("the state before the end");
    assert_eq!(before.agent_state(), AgentState::Idle);
    assert_eq!(before.since_ms(), 20_000, "idle since the turn ended");
    // Nothing is known of a moment before the last live report.
    assert_eq!(roster.live_before(TERMINAL, 19_999), None);
    // It survives a snapshot, and leaves with the terminal.
    let restored = AgentRoster::restore(&roster.snapshot().to_string()).expect("restores");
    assert_eq!(restored.live_before(TERMINAL, 5_000_000), Some(before));
    assert!(roster.retire_terminal(TERMINAL));
    assert_eq!(roster.live_before(TERMINAL, 5_000_000), None);
}

#[test]
fn an_agent_mid_turn_at_the_crash_is_live_as_working() {
    let mut roster = AgentRoster::default();
    hook(&mut roster, 1, 10_000, "SessionStart");
    hook(&mut roster, 2, 11_000, "UserPromptSubmit");
    hook(&mut roster, 3, 900_000, "SessionEnd");
    let before = roster.live_before(TERMINAL, 900_000).expect("live before the end");
    assert_eq!(before.agent_state(), AgentState::Working);
}
