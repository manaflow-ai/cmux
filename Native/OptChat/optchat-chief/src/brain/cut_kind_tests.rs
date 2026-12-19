use super::{Cut, cut_kind, ended_turn_text};
use crate::acpmux::UNCONFIRMED;
use crate::turn::TurnOutcome;

fn failed(error: &str) -> TurnOutcome {
    TurnOutcome {
        error: Some(error.to_owned()),
        ..TurnOutcome::default()
    }
}

/// Leo, 2026-11-03: "(turn failed on claude-sr2-pipe: session/new: no
/// answer within 200 s)" posted as the Chief's reply.
#[test]
fn session_new_timeout_runs_again() {
    let outcome = failed("session/new: no answer within 200 s");
    assert_eq!(cut_kind(&outcome), Some(Cut::Upstream));
}

#[test]
fn a_timeout_after_a_reply_or_elsewhere_still_fails() {
    let mut replied = failed("session/new: no answer within 200 s");
    replied.reply = Some("Let me check.".to_owned());
    assert_eq!(cut_kind(&replied), None);
    assert_eq!(cut_kind(&failed("session/new: env key refused")), None);
}

#[test]
fn an_uncertain_result_never_starts_an_automatic_replay() {
    for empty in ["NO_REPLY", "  "] {
        assert_eq!(
            ended_turn_text(
                Some(empty.into()),
                Some(UNCONFIRMED.into()),
                false,
                None,
                "turn failed"
            ),
            UNCONFIRMED
        );
    }
    for partial in [None, Some("I opened the workspace.".to_owned())] {
        let outcome = TurnOutcome {
            reply: partial.clone(),
            error: Some(UNCONFIRMED.into()),
            ..TurnOutcome::default()
        };
        assert!(cut_kind(&outcome).is_none());
        let text = |quiet| {
            ended_turn_text(
                partial.clone(),
                outcome.error.clone(),
                quiet,
                None,
                "turn failed",
            )
        };
        assert!(text(true).is_empty());
        let visible = text(false);
        assert!(visible.ends_with(UNCONFIRMED));
        assert!(!visible.contains("turn failed"));
        if let Some(start) = partial {
            assert!(visible.starts_with(&start));
        }
    }
}

#[test]
fn a_recovered_tool_failure_preserves_its_reason_without_another_cut() {
    let mut outcome = failed("API Error: 503");
    assert_eq!(cut_kind(&outcome), Some(Cut::Upstream));
    outcome.no_replay = true;
    assert_eq!(cut_kind(&outcome), None);
}
