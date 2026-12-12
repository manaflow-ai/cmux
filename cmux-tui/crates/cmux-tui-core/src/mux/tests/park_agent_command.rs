//! A Claude Code session that exits without `SessionEnd` (a lost hook) leaves its idle row in the
//! roster. A vim run after it is not that agent: the park paths must not end it so that the
//! respawn types `claude --resume` in its place. The fact is `command_is_agent`.

use super::*;
use crate::shell_history::ShellMark;

/// A Claude Code hook of `session`. The roster stamps a hook row with its commit time (now), not
/// `at_ms`; the test puts its `C` marks a minute before and after now.
fn hook(mux: &Mux, terminal_id: &TerminalPublicId, session: &str, event: &str, at_ms: u64) {
    let mut ingress = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        event,
        Some(terminal_id.as_str()),
        serde_json::json!({"session_id": session}),
    )
    .unwrap();
    crate::agent_hooks::stamp_agent_hook_observed_at(&mut ingress, at_ms);
    mux.append_journal_ingress(&ingress, "test", &format!("hook-{session}-{event}-{at_ms}"))
        .unwrap();
}

/// The one terminal's park facts now.
fn facts(mux: &Mux) -> park_eligibility::ParkFacts {
    assert!(mux.settle_agent_roster_for_test(), "the agent roster's owner settles");
    let candidates = mux.reclaim_candidates(None);
    assert_eq!(candidates.len(), 1, "fixture: one terminal");
    candidates[0].facts
}

#[test]
fn a_command_run_after_an_agent_whose_session_end_was_lost_is_not_parked_for_its_resume() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().expect("workspace terminal");
    let runtime = mux
        .with_state(|state| state.terminal_catalog.get(&terminal_id).cloned())
        .expect("the terminal has a runtime");
    let rules = park_eligibility::ParkRules {
        agents: true,
        running_commands: false,
        unused_before_prompt: true,
    };
    let t0 = crate::workspace_registry::unix_epoch_ms().unwrap();

    // `claude` starts (OSC 133 C), reports its session, and goes idle.
    runtime.shell_mark_for_test(ShellMark::CommandStart, t0 - 60_000);
    hook(&mux, &terminal_id, "sess-1", "SessionStart", t0);
    hook(&mux, &terminal_id, "sess-1", "Stop", t0 + 1);
    let agent = facts(&mux);
    assert!(agent.resumable_agent && agent.command_running, "fixture: {agent:?}");
    assert!(agent.command_is_agent, "the idle claude is the running command: {agent:?}");
    assert_eq!(park_eligibility::park_refusal(&agent, rules), None, "an idle agent parks");

    // claude exits; its `SessionEnd` is lost, so the idle row stays. vim starts.
    runtime.shell_mark_for_test(ShellMark::CommandEnd { exit_code: Some(0) }, t0 + 10_000);
    runtime.shell_mark_for_test(ShellMark::PromptStart, t0 + 10_000);
    runtime.shell_mark_for_test(ShellMark::CommandStart, t0 + 60_000);
    let vim = facts(&mux);
    assert!(vim.resumable_agent && vim.command_running, "fixture: the row stays: {vim:?}");
    assert!(!vim.command_is_agent, "vim started after the agent's last report: {vim:?}");
    assert_eq!(
        park_eligibility::park_refusal(&vim, rules),
        Some(park_eligibility::ParkRefusal::CommandRunning),
        "the park would end vim and resume claude in its place"
    );
    mux.close_surface(surface.id).unwrap();
}
