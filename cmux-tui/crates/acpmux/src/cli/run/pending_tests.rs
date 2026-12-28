use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;
use serde_json::json;

#[test]
fn parses_pending_flags_and_rejects_conflicts() -> Result<()> {
    let parsed = Cli::try_parse_from(["acpmux", "pending"])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert!(args.sessions.is_empty());
    assert!(!args.compact && !args.quiet && !args.count);

    let parsed = Cli::try_parse_from(["acpmux", "pending", "--compact", "review-1", "mini/s-2"])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert!(args.compact);
    assert_eq!(args.sessions, vec!["review-1", "mini/s-2"]);

    let parsed = Cli::try_parse_from(["acpmux", "pending", "-q", "-"])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert!(args.quiet);
    assert_eq!(args.sessions, vec!["-"]);

    let parsed = Cli::try_parse_from(["acpmux", "pending", "--count"])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert!(args.count);

    assert!(Cli::try_parse_from(["acpmux", "pending", "--compact", "-q"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "pending", "--compact", "--count"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "pending", "-q", "--count"]).is_err());
    Ok(())
}

#[test]
fn matches_session_filter_by_id_name_handle_and_peer() {
    let local = json!({"sessionId": "sid-1", "name": "Review-API", "handle": "rev"});
    let remote = json!({"sessionId": "sid-2", "name": "Build", "peer": "mini-3"});

    assert!(matches_session_filter(&local, &[]));
    assert!(matches_session_filter(&local, &["sid-1".into()]));
    assert!(matches_session_filter(&local, &["review-api".into()]));
    assert!(matches_session_filter(&local, &["REV".into()]));
    assert!(!matches_session_filter(&local, &["other".into()]));
    assert!(!matches_session_filter(&local, &["mini-3/sid-1".into()]));

    assert!(matches_session_filter(&remote, &["mini-3/sid-2".into()]));
    assert!(matches_session_filter(&remote, &["MINI-3/build".into()]));
    assert!(matches_session_filter(&remote, &["sid-2".into()]));
    assert!(!matches_session_filter(&remote, &["other-host/sid-2".into()]));
}

#[test]
fn render_pending_modes_match_contract() {
    let out = vec![json!({
        "session": "review-1",
        "sessionId": "sid-1",
        "permissionId": "perm-42",
        "title": "Run cargo test",
        "kind": "execute",
        "answer": "acpmux session allow review-1 perm-42"
    })];
    let held = vec![json!({
        "session": "coord",
        "sessionId": "sid-2",
        "fromName": "worker-1",
        "cause": "busy",
        "answer": "resend"
    })];

    let default_text = render_pending(&out, &held, &PendingArgs::default(), false);
    assert!(
        default_text
            .contains("Run cargo test [execute]  answer: acpmux session allow review-1 perm-42")
    );
    assert!(default_text.contains("message from worker-1 held by Claude Code (busy)"));

    let compact =
        render_pending(&out, &held, &PendingArgs { compact: true, ..Default::default() }, false);
    assert_eq!(
        compact,
        "review-1 [execute] Run cargo test id=perm-42\ncoord [held] from=worker-1 (busy)\n"
    );

    let quiet =
        render_pending(&out, &held, &PendingArgs { quiet: true, ..Default::default() }, false);
    assert_eq!(quiet, "perm-42\n");
    assert_eq!(
        render_pending(&[], &[], &PendingArgs { quiet: true, ..Default::default() }, false),
        ""
    );

    let count_text =
        render_pending(&out, &held, &PendingArgs { count: true, ..Default::default() }, false);
    assert_eq!(count_text, "2\n");

    let count_json: Value = serde_json::from_str(&render_pending(
        &out,
        &held,
        &PendingArgs { count: true, ..Default::default() },
        true,
    ))
    .unwrap();
    assert_eq!(count_json, json!({"pending": 1, "heldMessages": 1, "total": 2}));
}
