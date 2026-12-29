use super::*;
use serde_json::json;

#[test]
fn parses_single_and_multi_status_filters() {
    assert!(parse_status_filters(None).is_empty());
    assert_eq!(parse_status_filters(Some("running")), vec!["running"]);
    assert_eq!(
        parse_status_filters(Some(" Running , waiting , , idle ")),
        vec!["running", "waiting", "idle"]
    );
    assert_eq!(daemon_status_filter(&["running".into()]), Some("running"));
    assert_eq!(daemon_status_filter(&["waiting".into()]), None);
    assert_eq!(daemon_status_filter(&["stuck".into()]), None);
    assert_eq!(daemon_status_filter(&["running".into(), "idle".into()]), None);
    assert!(exclude_closed_for_statuses(&["running".into(), "waiting".into()]));
    assert!(!exclude_closed_for_statuses(&["running".into(), "closed".into()]));
    assert!(!exclude_closed_for_statuses(&[]));
}

#[test]
fn matches_multi_status_and_waiting_and_stuck() {
    let running = json!({"status": "running", "pendingPermissions": 0});
    let waiting = json!({"status": "idle", "pendingPermissions": 2});
    let stuck = json!({"status": "running", "state": "stuck", "pendingPermissions": 0});
    let closed = json!({"status": "closed", "pendingPermissions": 0});

    let rw = parse_status_filters(Some("running,waiting"));
    assert!(status_matches(&running, &rw));
    assert!(status_matches(&waiting, &rw));
    assert!(!status_matches(&closed, &rw));

    let st = parse_status_filters(Some("stuck"));
    assert!(status_matches(&stuck, &st));
    assert!(!status_matches(&running, &st));
}

#[test]
fn matches_cwd_case_insensitively() {
    let row = json!({"cwd": "/Users/cmux/Projects/Cmux-Infra"});
    assert!(cwd_matches(&row, None));
    assert!(cwd_matches(&row, Some("   ")));
    assert!(cwd_matches(&row, Some("cmux-infra")));
    assert!(cwd_matches(&row, Some("/users/cmux")));
    assert!(!cwd_matches(&row, Some("cmux-ci")));
    assert!(!cwd_matches(&json!({}), Some("cmux")));
}

#[test]
fn closed_and_waiting_summary_predicates_handle_multi_status() {
    let rc = parse_status_filters(Some("running,closed"));
    assert!(!exclude_closed_for_statuses(&rc));
    assert!(!only_closed_statuses(&rc));
    assert!(!only_waiting_statuses(&rc));

    let closed_only = parse_status_filters(Some("closed"));
    assert!(!exclude_closed_for_statuses(&closed_only));
    assert!(only_closed_statuses(&closed_only));
    assert!(!only_waiting_statuses(&closed_only));

    let rw = parse_status_filters(Some("running,waiting"));
    assert!(exclude_closed_for_statuses(&rw));
    assert!(!only_closed_statuses(&rw));
    assert!(!only_waiting_statuses(&rw));

    let wait_only = parse_status_filters(Some("waiting"));
    assert!(exclude_closed_for_statuses(&wait_only));
    assert!(!only_closed_statuses(&wait_only));
    assert!(only_waiting_statuses(&wait_only));
}

#[test]
fn quiet_session_key_emits_unambiguous_session_ids() {
    assert_eq!(quiet_session_key(&json!({"name": "review", "sessionId": "sid-1"})), "sid-1");
    assert_eq!(quiet_session_key(&json!({"name": "", "sessionId": "sid-2"})), "sid-2");
    assert_eq!(
        quiet_session_key(&json!({"name": "review", "sessionId": "sid-3", "peer": "host-a"})),
        "host-a/sid-3"
    );
    assert_eq!(
        quiet_session_key(
            &json!({"name": "review", "sessionId": "host-a/sid-4", "peer": "host-a"})
        ),
        "host-a/sid-4"
    );
    let rendered = render_quiet(&[
        json!({"name": "review", "sessionId": "sid-1"}),
        json!({"name": "review", "sessionId": "sid-2", "peer": "host-a"}),
    ]);
    assert_eq!(rendered, "sid-1\nhost-a/sid-2\n");
}

#[test]
fn sort_sessions_orders_by_updated_name_status_turns_and_reverse() {
    let mut rows = vec![
        json!({"sessionId": "s-idle", "name": "Bravo", "status": "idle", "updatedAt": 200, "turns": 5}),
        json!({"sessionId": "s-run", "name": "charlie", "status": "running", "updatedAt": 100, "turns": 20}),
        json!({"sessionId": "s-wait", "name": "alpha", "status": "ready", "pendingPermissions": 1, "updatedAt": 300, "turns": 2}),
        json!({"sessionId": "s-closed", "name": "Delta", "status": "closed", "updatedAt": 400, "turns": 50}),
    ];

    let ids = |r: &[Value]| -> Vec<String> {
        r.iter()
            .map(|v| v.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned())
            .collect()
    };

    sort_sessions(&mut rows, Some("updated"), false);
    assert_eq!(ids(&rows), vec!["s-closed", "s-wait", "s-idle", "s-run"]);

    sort_sessions(&mut rows, None, true);
    assert_eq!(ids(&rows), vec!["s-run", "s-idle", "s-wait", "s-closed"]);

    sort_sessions(&mut rows, Some("name"), false);
    assert_eq!(ids(&rows), vec!["s-wait", "s-idle", "s-run", "s-closed"]);

    sort_sessions(&mut rows, Some("name"), true);
    assert_eq!(ids(&rows), vec!["s-closed", "s-run", "s-idle", "s-wait"]);

    sort_sessions(&mut rows, Some("status"), false);
    assert_eq!(ids(&rows), vec!["s-run", "s-wait", "s-idle", "s-closed"]);

    sort_sessions(&mut rows, Some("turns"), false);
    assert_eq!(ids(&rows), vec!["s-closed", "s-run", "s-idle", "s-wait"]);

    sort_sessions(&mut rows, Some("turns"), true);
    assert_eq!(ids(&rows), vec!["s-wait", "s-idle", "s-run", "s-closed"]);
}

#[test]
fn parses_ls_sort_and_reverse_flags_and_rejects_conflicts() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let parsed = Cli::try_parse_from(["acpmux", "ls", "--sort", "turns", "-r", "-q"])?;
    let Some(Command::Ls(args)) = parsed.command else {
        anyhow::bail!("expected Ls");
    };
    assert_eq!(args.sort.as_deref(), Some("turns"));
    assert!(args.reverse);
    assert!(args.quiet);

    assert!(Cli::try_parse_from(["acpmux", "ls", "--sort", "bogus"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--sort", "name", "--leads"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "-r", "--cursor", "abc"]).is_err());
    Ok(())
}

#[test]
fn sort_sessions_by_name_falls_back_past_null_and_breaks_ties_by_updated_desc() {
    let mut rows = vec![
        json!({"sessionId": "sid-old", "name": "review", "updatedAt": 100}),
        json!({"sessionId": "sid-new", "name": "Review", "updatedAt": 500}),
        json!({"sessionId": "sid-handle", "name": null, "handle": "alpha-handle", "updatedAt": 200}),
        json!({"sessionId": "a-fallback", "name": "   ", "handle": null, "updatedAt": 300}),
    ];
    sort_sessions(&mut rows, Some("name"), false);
    let ids: Vec<&str> =
        rows.iter().map(|v| v.get("sessionId").and_then(Value::as_str).unwrap_or("")).collect();
    assert_eq!(ids, vec!["a-fallback", "sid-handle", "sid-new", "sid-old"]);
}

#[test]
fn parses_ls_count_and_archived_quiet_flags() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let parsed = Cli::try_parse_from(["acpmux", "ls", "--status", "stuck", "--count"])?;
    let Some(Command::Ls(args)) = parsed.command else {
        anyhow::bail!("expected Ls");
    };
    assert!(args.count);

    let parsed = Cli::try_parse_from(["acpmux", "ls", "--archived", "-q"])?;
    let Some(Command::Ls(args)) = parsed.command else {
        anyhow::bail!("expected Ls");
    };
    assert!(args.archived);
    assert!(args.quiet);

    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "-q"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "-w"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "--leads"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "--fields", "name"]).is_err());
    Ok(())
}

#[test]
fn summarizes_and_renders_sessions() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let rows = vec![
        json!({"sessionId": "s1", "status": "running", "agent": "claude", "pendingPermissions": 1}),
        json!({"sessionId": "s2", "status": "idle", "agent": "claude", "peer": "host-a"}),
        json!({"sessionId": "s3", "status": "idle", "harness": "codex", "peer": "host-a", "pendingPermissions": 2}),
    ];
    let doc = summarize_sessions(&rows);
    assert_eq!(doc["total"], json!(3));
    assert_eq!(doc["byStatus"], json!({"idle": 2, "running": 1}));
    assert_eq!(doc["byAgent"], json!({"claude": 2, "codex": 1}));
    assert_eq!(doc["byHost"], json!({"host-a": 2, "local": 1}));
    assert_eq!(doc["pendingPermissions"], json!(2));

    let text = render_summary(&doc);
    assert_eq!(
        text,
        "total=3 | status: idle=2 running=1 | agent: claude=2 codex=1 | host: host-a=2 local=1 | pending=2\n"
    );

    let empty = summarize_sessions(&[]);
    assert_eq!(render_summary(&empty), "total=0\n");

    let parsed = Cli::try_parse_from(["acpmux", "ls", "--summary"])?;
    let Some(Command::Ls(args)) = parsed.command else {
        anyhow::bail!("expected Ls");
    };
    assert!(args.summary);

    assert!(Cli::try_parse_from(["acpmux", "ls", "--summary", "--count"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--summary", "-q"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--summary", "-w"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--summary", "--leads"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--summary", "--fields", "name"]).is_err());
    Ok(())
}

#[test]
fn filters_by_agent_exclude_agent_and_exclude_status() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let claude_run = json!({"sessionId": "s1", "status": "running", "agent": "claude"});
    let codex_idle = json!({"sessionId": "s2", "status": "idle", "harness": "codex"});
    let gemini_wait =
        json!({"sessionId": "s3", "status": "ready", "agent": "gemini", "pendingPermissions": 1});

    let inc_agents = parse_csv_filters(&["claude,codex".to_owned()]);
    let exc_agents = parse_csv_filters(&["codex".to_owned()]);
    assert!(agent_matches(&claude_run, &inc_agents, &[]));
    assert!(agent_matches(&codex_idle, &inc_agents, &[]));
    assert!(!agent_matches(&gemini_wait, &inc_agents, &[]));
    assert!(agent_matches(&claude_run, &inc_agents, &exc_agents));
    assert!(!agent_matches(&codex_idle, &inc_agents, &exc_agents));

    let exc_status = parse_csv_filters(&["idle,waiting".to_owned()]);
    assert!(status_not_excluded(&claude_run, &exc_status));
    assert!(!status_not_excluded(&codex_idle, &exc_status));
    assert!(!status_not_excluded(&gemini_wait, &exc_status));
    assert!(status_not_excluded(&codex_idle, &[]));

    let parsed = Cli::try_parse_from([
        "acpmux",
        "ls",
        "--agent",
        "claude,codex",
        "--exclude-agent",
        "codex",
        "--exclude-status",
        "closed,idle",
    ])?;
    let Some(Command::Ls(args)) = parsed.command else {
        anyhow::bail!("expected Ls");
    };
    assert_eq!(parse_csv_filters(&args.agents), vec!["claude", "codex"]);
    assert_eq!(parse_csv_filters(&args.exclude_agents), vec!["codex"]);
    assert_eq!(parse_csv_filters(&args.exclude_status), vec!["closed", "idle"]);

    assert!(Cli::try_parse_from(["acpmux", "ls", "--leads", "--agent", "claude"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--leads", "--exclude-status", "idle"]).is_err());
    Ok(())
}
