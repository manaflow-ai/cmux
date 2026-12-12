//! An agent CLI's own OSC 7501 finish beside its hooks' finish of the same
//! turn: one notification per turn, and a later program's finish still posts.

use super::*;

/// An agent CLI that reports its own turn's end in an OSC 7501 record (Claude
/// Code's `claude-code is done`, agy's `antigravity is done`) while its hooks
/// report the same turn posted two banners for one turn (measured on the
/// 2026-12-07 nightly: "Claude finished" and "claude-code is done" in the same
/// second on one terminal). While the hooks report the turn, the hook's finish
/// is the one; the record's other alerts (a wait, a sign-in, a failure) and
/// any other program's notifications still post, and a terminal with no hook
/// session keeps the record's finish.
#[test]
fn a_hook_reported_turn_end_is_one_notification_not_two() {
    use ghostty_vt::ProgramStatusState;

    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let titles = |mux: &Mux| {
        let mut titles = mux
            .resource_notifications(16)
            .into_iter()
            .map(|notification| notification.title)
            .collect::<Vec<_>>();
        titles.reverse();
        titles
    };
    let ingress = |event: &str, native: Value| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "antigravity",
            event,
            Some(&terminal_id.to_string()),
            native,
        )
        .unwrap()
    };

    // No hook session on the terminal: the program's own finish is the one notification.
    surface.post_program_status_alerts_for_test(vec![program_alert(
        ProgramStatusState::Done,
        "antigravity is done",
    )]);
    assert_eq!(titles(&mux), ["antigravity is done"]);

    mux.apply_agent_hook_record(
        &ingress("SessionStart", serde_json::json!({"conversationId": "conv-agy-2"})),
        1,
    )
    .unwrap();
    mux.apply_agent_hook_record(
        &ingress("PreInvocation", serde_json::json!({"conversationId": "conv-agy-2"})),
        2,
    )
    .unwrap();
    // Over a second after the first finish, so the rate limit lets the next one through.
    surface.forget_notification_rate_limit_for_test();
    // One batch, in one second: the dropped finish takes no slot, so the
    // sign-in it comes with still posts.
    surface.post_program_status_alerts_for_test(vec![
        program_alert(ProgramStatusState::Done, "antigravity is done"),
        program_alert(ProgramStatusState::Blocked, "antigravity needs sign-in"),
    ]);
    mux.apply_agent_hook_record(
        &ingress(
            "Stop",
            serde_json::json!({"conversationId": "conv-agy-2", "fullyIdle": true, "message": "All done"}),
        ),
        3,
    )
    .unwrap();
    // The record's finish written just after the hook's Stop is the same turn's.
    surface.forget_notification_rate_limit_for_test();
    surface.post_program_status_alerts_for_test(vec![program_alert(
        ProgramStatusState::Done,
        "antigravity is done",
    )]);
    assert_eq!(
        titles(&mux),
        ["antigravity is done", "antigravity needs sign-in", "Antigravity finished"],
        "the hook's finish is the turn's one notification"
    );
}

/// A hook session that never ended (Rovo Dev sends no SessionEnd; an agent
/// killed mid-session) does not silence the finish of a program that runs
/// later in the same terminal.
#[test]
fn a_finish_long_after_the_hooks_last_turn_still_posts() {
    use ghostty_vt::ProgramStatusState;

    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str, native: Value| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "antigravity",
            event,
            Some(&terminal_id.to_string()),
            native,
        )
        .unwrap()
    };
    for (sequence, event) in ["SessionStart", "PreInvocation", "Stop"].into_iter().enumerate() {
        mux.apply_agent_hook_record(
            &ingress(event, serde_json::json!({"conversationId": "conv-agy-3", "fullyIdle": true})),
            u64::try_from(sequence).unwrap() + 1,
        )
        .unwrap();
    }
    // The hooks' last turn ended a minute ago; the session never sent its end.
    {
        let mut records = mux.agent_records.lock().unwrap();
        let record = records.get_mut(&terminal_id).expect("a hook record");
        assert_eq!(record.source, AgentSource::Hook);
        record.since_ms = record.since_ms.saturating_sub(60_000);
    }
    let before = mux.resource_notifications(16).len();
    surface.post_program_status_alerts_for_test(vec![program_alert(
        ProgramStatusState::Done,
        "claude-code is done",
    )]);
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), before + 1);
    assert_eq!(posted[0].title, "claude-code is done");
}

fn program_alert(
    state: ghostty_vt::ProgramStatusState,
    title: &str,
) -> crate::program_status::ProgramStatusAlert {
    crate::program_status::ProgramStatusAlert {
        id: String::new(),
        title: title.into(),
        body: String::new(),
        state,
    }
}
