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
fn query_matches_across_name_id_peer_cwd_harness_and_tags() {
    let row = json!({
        "sessionId": "sid-99",
        "name": "Wave-Worker",
        "peer": "host-a",
        "cwd": "/work/cmux-infra",
        "harness": "claude",
        "tags": {"area": "ergonomics", "wave": 11}
    });
    assert!(query_matches(&row, None));
    assert!(query_matches(&row, Some("")));
    assert!(query_matches(&row, Some("wave-worker")));
    assert!(query_matches(&row, Some("sid-99")));
    assert!(query_matches(&row, Some("HOST-A")));
    assert!(query_matches(&row, Some("cmux-infra")));
    assert!(query_matches(&row, Some("CLAUDE")));
    assert!(query_matches(&row, Some("ergonomics")));
    assert!(query_matches(&row, Some("area")));
    assert!(query_matches(&row, Some("11")));
    assert!(!query_matches(&row, Some("nonexistent")));
}

#[test]
fn parses_ls_query_grep_and_count_and_rejects_conflicts() -> Result<()> {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    let q = Cli::try_parse_from(["acpmux", "ls", "--grep", "ergonomics", "--count"])?;
    let Some(Command::Ls(args)) = q.command else {
        anyhow::bail!("expected Ls");
    };
    assert_eq!(args.query.as_deref(), Some("ergonomics"));
    assert!(args.count);

    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "-q"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--count", "--sort", "name"]).is_err());
    assert!(Cli::try_parse_from(["acpmux", "ls", "--query", "foo", "--leads"]).is_err());
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn ls_count_and_query_outputs_cover_live_closed_status_json_and_relay_warnings() -> Result<()>
{
    use crate::cli::list_read::Via;
    use crate::client::Client;
    use crate::ls_far::{self, FAR_BUDGET};
    use crate::test_support::list_daemon::{self, Serves};
    use clap::Parser as _;

    #[derive(clap::Parser)]
    struct Argv {
        #[command(flatten)]
        ls: LsArgs,
    }
    let parse = |argv: &[&str]| -> Result<LsArgs> {
        Ok(Argv::try_parse_from(std::iter::once("ls").chain(argv.iter().copied()))?.ls)
    };

    let now = crate::store::now_ms();
    let at = |n: u64| now.saturating_sub(600_000).saturating_add(n.saturating_mul(1_000));
    let daemon = list_daemon::serve(Serves::List, |hub| {
        let mut count = 0usize;
        for row in [
            list_daemon::meta(
                "s-idle",
                "alpha-idle",
                "idle",
                at(10),
                json!({"area": "ergonomics"}),
            ),
            list_daemon::meta(
                "s-run",
                "beta-run",
                "running",
                at(20),
                json!({"area": "ergonomics"}),
            ),
            list_daemon::meta(
                "s-closed",
                "gamma-old",
                "closed",
                at(30),
                json!({"area": "ergonomics"}),
            ),
        ] {
            if let Ok(meta) = row {
                hub.insert_test_session(meta);
                count += 1;
            }
        }
        count
    })
    .await?;
    let client = Client::connect(&daemon.path).await?;
    let run = |argv: &[&str], json_out: bool| {
        let client = client.clone();
        let parsed = parse(argv);
        async move { super::super::ls::output(parsed?, json_out, &client, Via::V1, now).await }
    };

    // Default `--count` counts live rows only (matching `-q` and compact text).
    assert_eq!(run(&["--count"], false).await?, "2\n");
    let default_json: Value = serde_json::from_str(&run(&["--count"], true).await?)?;
    assert_eq!(default_json["count"], 2);

    // `--all`, `--closed`, and `--status` control which rows are counted.
    assert_eq!(run(&["--count", "--all"], false).await?, "3\n");
    let all_json: Value = serde_json::from_str(&run(&["--count", "--all"], true).await?)?;
    assert_eq!(all_json["count"], 3);

    assert_eq!(run(&["--count", "--closed"], false).await?, "1\n");
    let closed_json: Value = serde_json::from_str(&run(&["--count", "--closed"], true).await?)?;
    assert_eq!(closed_json["count"], 1);

    assert_eq!(run(&["--count", "--status", "running"], false).await?, "1\n");
    let running_json: Value =
        serde_json::from_str(&run(&["--count", "--status", "running"], true).await?)?;
    assert_eq!(running_json["count"], 1);

    assert_eq!(run(&["--count", "--status", "running,closed"], false).await?, "2\n");
    let mixed_json: Value =
        serde_json::from_str(&run(&["--count", "--status", "running,closed"], true).await?)?;
    assert_eq!(mixed_json["count"], 2);

    // `--query` narrows both regular JSON listings and `--count` results.
    let queried: Value = serde_json::from_str(&run(&["--query", "beta"], true).await?)?;
    let ids: Vec<&str> = queried["sessions"]
        .as_array()
        .map(|rows| {
            rows.iter().filter_map(|r| r.get("sessionId").and_then(Value::as_str)).collect()
        })
        .unwrap_or_default();
    assert_eq!(ids, vec!["s-run"]);
    assert_eq!(run(&["--query", "beta", "--count"], false).await?, "1\n");
    let query_count_json: Value =
        serde_json::from_str(&run(&["--query", "beta", "--count"], true).await?)?;
    assert_eq!(query_count_json["count"], 1);
    assert_eq!(run(&["--query", "ergonomics", "--all", "--count"], false).await?, "3\n");

    // Stalled and cached-stale relays preserve the warning on stderr while stdout stays clean.
    let dir = tempfile::tempdir()?;
    let cache = dir.path().join(ls_far::CACHE_FILE);
    let far_stalled = ls_far::start_with(
        Some(ls_far::tests::stalled_relay()),
        cache.clone(),
        Some(client.clone()),
        FAR_BUDGET,
    );
    let (stalled_out, stalled_warn) = super::super::ls::scoped_output_with_far(
        parse(&["--count"])?,
        false,
        &client,
        Via::V1,
        now,
        far_stalled,
    )
    .await?;
    assert_eq!(stalled_out, "2\n");
    assert!(
        stalled_warn.as_deref().is_some_and(|w| w.contains("not listed")),
        "expected missing-machines warning on stderr, got {stalled_warn:?}"
    );

    let remote_row = json!({
        "peer": "host-b",
        "sessionId": "r-1",
        "name": "host-b/worker",
        "status": "idle",
        "updatedAt": now.saturating_sub(1)
    });
    ls_far::write_cache(&cache, "sh", &[remote_row], now.saturating_sub(120_000));
    let far_cached_text = ls_far::start_with(
        Some(ls_far::tests::stalled_relay()),
        cache.clone(),
        Some(client.clone()),
        FAR_BUDGET,
    );
    let (cached_text, cached_warn) = super::super::ls::scoped_output_with_far(
        parse(&["--count"])?,
        false,
        &client,
        Via::V1,
        now,
        far_cached_text,
    )
    .await?;
    assert_eq!(cached_text, "3\n");
    assert!(
        cached_warn.as_deref().is_some_and(|w| w.contains("from the last listing")),
        "expected stale-relay warning on stderr, got {cached_warn:?}"
    );

    let far_cached_json = ls_far::start_with(
        Some(ls_far::tests::stalled_relay()),
        cache,
        Some(client.clone()),
        FAR_BUDGET,
    );
    let (cached_json_out, cached_json_warn) = super::super::ls::scoped_output_with_far(
        parse(&["--count"])?,
        true,
        &client,
        Via::V1,
        now,
        far_cached_json,
    )
    .await?;
    let cached_json: Value = serde_json::from_str(&cached_json_out)?;
    assert_eq!(cached_json["count"], 3);
    assert_eq!(cached_json["remote"]["state"], "stale");
    assert!(cached_json_warn.as_deref().is_some_and(|w| w.contains("from the last listing")));

    Ok(())
}
