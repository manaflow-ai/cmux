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
    let remote_bare = json!({"sessionId": "sid-2", "name": "Build", "peer": "mini-3"});
    // Real `remote_summary` format stores peer rows with `host/name` in `name`.
    let remote_prefixed = json!({"sessionId": "sid-3", "name": "mini-3/Build", "handle": "mini-3/bld", "peer": "mini-3"});

    assert!(matches_session_filter(&local, &[]));
    assert!(matches_session_filter(&local, &["sid-1".into()]));
    assert!(matches_session_filter(&local, &["review-api".into()]));
    assert!(matches_session_filter(&local, &["REV".into()]));
    assert!(!matches_session_filter(&local, &["other".into()]));
    assert!(!matches_session_filter(&local, &["mini-3/sid-1".into()]));

    assert!(matches_session_filter(&remote_bare, &["mini-3/sid-2".into()]));
    assert!(matches_session_filter(&remote_bare, &["MINI-3/build".into()]));
    assert!(matches_session_filter(&remote_bare, &["sid-2".into()]));
    assert!(!matches_session_filter(&remote_bare, &["other-host/sid-2".into()]));

    assert!(matches_session_filter(&remote_prefixed, &["mini-3/build".into()]));
    assert!(matches_session_filter(&remote_prefixed, &["MINI-3/Build".into()]));
    assert!(matches_session_filter(&remote_prefixed, &["mini-3/bld".into()]));
    assert!(matches_session_filter(&remote_prefixed, &["mini-3/sid-3".into()]));
    assert!(matches_session_filter(&remote_prefixed, &["build".into()]));
    assert!(matches_session_filter(&remote_prefixed, &["sid-3".into()]));
    assert!(!matches_session_filter(&remote_prefixed, &["other-host/build".into()]));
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

#[test]
fn render_pending_compact_collapses_multiline_titles_and_causes() {
    let out = vec![json!({
        "session": "review-1",
        "sessionId": "sid-1",
        "permissionId": "perm-99",
        "title": "AskUserQuestion:\n  Should we proceed?\r\n  Option A / Option B",
        "kind": "ask\nquestion",
        "answer": "answer in app"
    })];
    let held = vec![json!({
        "session": "coord",
        "sessionId": "sid-2",
        "fromName": "worker-1",
        "cause": "held\nby policy",
        "answer": "resend"
    })];
    let compact =
        render_pending(&out, &held, &PendingArgs { compact: true, ..Default::default() }, false);
    let lines: Vec<&str> = compact.lines().collect();
    assert_eq!(lines.len(), 2, "compact output must stay one line per item: {compact:?}");
    assert_eq!(
        lines[0],
        "review-1 [ask question] AskUserQuestion: Should we proceed? Option A / Option B id=perm-99"
    );
    assert_eq!(lines[1], "coord [held] from=worker-1 (held by policy)");
}

#[test]
fn parses_and_matches_pending_kind_and_summary_flags() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let parsed = Cli::try_parse_from([
        "acpmux",
        "pending",
        "--kind",
        "execute,Question",
        "--kind",
        "held",
        "--summary",
    ])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert!(args.summary);
    assert_eq!(parse_kind_filters(&args.kinds), vec!["execute", "question", "held"]);

    let exec_item = json!({"kind": "execute", "question": false});
    let q_item = json!({"kind": "other", "question": true});
    let edit_item = json!({"kind": "edit", "question": false});
    assert!(matches_pending_kind(&exec_item, &["execute".to_owned()]));
    assert!(!matches_pending_kind(&edit_item, &["execute".to_owned()]));
    assert!(matches_pending_kind(&q_item, &["question".to_owned()]));
    assert!(matches_pending_kind(&edit_item, &[]));

    assert!(Cli::try_parse_from(["acpmux", "pending", "--summary", "--count"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "pending", "--summary", "--compact"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "pending", "--summary", "-q"]).is_err());
    Ok(())
}

#[test]
fn render_pending_summary_text_and_json() {
    let out = vec![
        json!({"session": "alpha", "sessionId": "s1", "kind": "execute", "permissionId": "p1"}),
        json!({"session": "alpha", "sessionId": "s1", "kind": "execute", "permissionId": "p2"}),
        json!({"session": "beta", "sessionId": "s2", "kind": "edit", "permissionId": "p3"}),
    ];
    let held = vec![json!({"session": "beta", "sessionId": "s2", "fromName": "gamma"})];
    let args = PendingArgs { summary: true, ..Default::default() };

    let txt = render_pending(&out, &held, &args, false);
    assert_eq!(
        txt,
        "total=4 pending=3 held=1 | kind: execute=2 edit=1 held=1 | sessions: alpha=2 beta=2\n"
    );

    let doc: Value = serde_json::from_str(&render_pending(&out, &held, &args, true)).unwrap();
    assert_eq!(doc["total"], json!(4));
    assert_eq!(doc["pending"], json!(3));
    assert_eq!(doc["heldMessages"], json!(1));
    assert_eq!(doc["byKind"], json!({"edit": 1, "execute": 2, "held": 1}));
    assert_eq!(doc["bySession"], json!({"alpha": 2, "beta": 2}));

    assert_eq!(render_pending(&[], &[], &args, false), "total=0 pending=0 held=0\n");
}

#[test]
fn parses_and_filters_pending_exclude_kind() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let parsed = Cli::try_parse_from([
        "acpmux",
        "pending",
        "--exclude-kind",
        "held,question",
        "--exclude-kind",
        "EDIT",
    ])?;
    let Some(Command::Pending(args)) = parsed.command else {
        anyhow::bail!("expected Pending");
    };
    assert_eq!(parse_kind_filters(&args.exclude_kinds), vec!["held", "question", "edit"]);

    let exec_item = json!({"kind": "execute", "question": false});
    let q_item = json!({"kind": "other", "question": true});
    let edit_item = json!({"kind": "edit", "question": false});
    let exc = vec!["question".to_owned(), "edit".to_owned()];
    assert!(matches_pending_kind_filters(&exec_item, &[], &exc));
    assert!(!matches_pending_kind_filters(&q_item, &[], &exc));
    assert!(!matches_pending_kind_filters(&edit_item, &[], &exc));
    assert!(!matches_pending_kind_filters(
        &exec_item,
        &["execute".to_owned()],
        &["execute".to_owned()]
    ));
    Ok(())
}
