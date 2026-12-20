use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser;

const WS: &str = "ws_11111111111111111111111111111111";
const OTHER: &str = "ws_22222222222222222222222222222222";
const TAB: &str = "tab_33333333333333333333333333333333";
const KEY: &str = "abcdefabcdefabcdefabcdefabcdefab";
const ENV: &str = "ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB";

fn app() -> Value {
    json!({
        "workspaces": [{"id": WS, "extra": {"key": KEY}}, {"id": OTHER}],
        "screens": [{"id": "left", "workspace_id": WS}, {"id": "right", "workspace_id": OTHER}],
        "panes": [{"id": "p1", "screen_id": "left"}, {"id": "p2", "screen_id": "right"}],
        "tabs": [
            {"id": TAB, "content_kind": "conversation", "pane_id": "p2",
             "extra": {"conversation": {
                 "agent_session": {"session": "chat", "harness": "claude", "ignored": "private"},
                 "draft": "private"
             }}},
            {"id": "tab_44444444444444444444444444444444", "content_kind": "terminal",
             "content_id": "term", "pane_id": "p1"}
        ],
        "terminals": [{"command": "private"}]
    })
}

#[test]
fn who_accepts_json_on_either_side_and_refuses_mixed_targets() {
    let cli = Cli::try_parse_from(["acpmux", "who", "--workspace", "current", "--json"]).unwrap();
    assert!(cli.json);
    assert!(
        matches!(cli.command, Some(Command::Who(WhoArgs { workspace: Some(w), tab: None, .. })) if w == "current")
    );
    let cli = Cli::try_parse_from(["acpmux", "--json", "who", "--tab", TAB]).unwrap();
    assert!(cli.json);
    assert!(
        matches!(cli.command, Some(Command::Who(WhoArgs { tab: Some(t), workspace: None, .. })) if t == TAB)
    );
    assert!(Cli::try_parse_from(["acpmux", "who", "--tab", TAB, "--workspace", WS]).is_err());
}

#[test]
fn snapshot_locates_all_tabs_and_maps_current_uuid_to_the_public_workspace() {
    let snapshot: Snapshot = serde_json::from_value(app()).unwrap();
    let p = snapshot.request(None, None, "", Some(ENV)).unwrap();
    assert_eq!(p["workspace"], WS);
    assert_eq!(p["workspace_key"], KEY);
    assert_eq!(p["tabs"][0]["workspace_id"], OTHER);
    assert_eq!(p["tabs"][1]["workspace_id"], WS);
    assert_eq!(p["tabs"][1]["content_id"], "term");
    assert_eq!(p["tabs"][0]["extra"]["conversation"]["agent_session"]["session"], "chat");
    assert!(!p.to_string().contains("private"));
    assert_eq!(snapshot.request(None, None, "chat", Some(ENV)).unwrap()["workspace"], OTHER);
    assert_eq!(snapshot.request(Some(WS), None, "chat", None).unwrap()["workspace"], WS);
    assert!(snapshot.request(None, None, "", None).is_err());
}

/// A tab the snapshot has not placed yet (mid-move) is left out instead of failing the roster.
#[test]
fn moved_chat_found_via_agent_without_env_and_unplaced_tabs_are_left_out() {
    let mut data = app();
    data["tabs"][0]["extra"] = Value::Null;
    data["tabs"][0]["agent"] = json!({"session": "chat", "bound": true});
    let mut snapshot: Snapshot = serde_json::from_value(data).unwrap();
    assert_eq!(snapshot.request(None, None, "chat", None).unwrap()["workspace"], OTHER);
    snapshot.panes.clear();
    let params = snapshot.request(Some(WS), None, "", None).unwrap();
    assert_eq!(params["tabs"], json!([]));
}

#[cfg(unix)]
#[tokio::test]
async fn cmux_snapshot_uses_the_callers_socket_and_resolves_links_before_rpc() -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir()?;
    let bin = dir.path().join("cmux");
    std::fs::write(
        &bin,
        format!(
            "#!/bin/sh\n[ \"$*\" = '--json session current snapshot' ] || exit 1\n[ \"$CMUX_SOCKET_PATH\" = chat ] || exit 2\necho '{}'\n",
            app()
        ),
    )?;
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700))?;
    let env = HashMap::from([
        ("CMUX_BIN".to_owned(), bin.to_string_lossy().into_owned()),
        ("CMUX_SOCKET_PATH".to_owned(), "chat".to_owned()),
        ("CMUX_WORKSPACE_ID".to_owned(), ENV.to_owned()),
    ]);
    crate::tool_env::scope(env, async {
        let query = params_for_session(Some("current"), None, "").await?;
        assert_eq!(query["workspace"], WS);
        let ws = format!("cmux-nightly://workspace/{OTHER}");
        assert_eq!(params_for_session(Some(&ws), None, "").await?["workspace"], OTHER);
        let tab = format!("cmux-dev-test://tab/{TAB}");
        let query = params_for_session(None, Some(&tab), "").await?;
        assert_eq!(query["link"], TAB);
        assert!(query.get("workspace").is_none());
        assert!(params_for_session(None, Some("https://tab/tab_123"), "").await.is_err());
        Ok(())
    })
    .await
}

#[test]
fn one_line_per_agent_and_explicit_empty_tab_message() {
    let answer = json!({"sessions": [
        {"name": "fix", "session": "s", "title": "two\nlines", "harness": "claude",
         "host_name": "laptop", "state": "live", "agent_link": "cmux://agent/claude/s",
         "tab_link": "cmux://tab/t"},
        {"session": null, "name": "New Tab", "state": "unknown", "tab_link": "cmux://tab/empty"}
    ]});
    let result = text(&answer);
    assert_eq!(result.lines().count(), 2);
    assert!(
        result
            .contains("fix  claude  laptop  live  two lines  cmux://agent/claude/s  cmux://tab/t")
    );
    assert!(result.contains("New Tab (empty tab)"));
    assert_eq!(
        text(&json!({"sessions": [], "message": "no agent in this tab"})),
        "no agent in this tab\n"
    );
}

#[test]
fn model_workspace_link_finds_hook_agent_even_before_daemon_adoption() {
    let mut data = app();
    data["agents"] = json!([
        {"terminal_id":"term","state":"working","updated_at_ms":"40",
         "extra":{"agent_session_id":"current","agent":"gemini","last_reply":"private"}},
        {"terminal_id":"term","state":"idle","updated_at_ms":"3",
         "extra":{"agent_session_id":"old","agent":"claude"}},
        {"terminal_id":"term","state":"done","updated_at_ms":"50",
         "extra":{"agent_session_id":"done","agent":"codex"}}
    ]);
    let snapshot: Snapshot = serde_json::from_value(data).unwrap();
    assert_eq!(snapshot.request(None, None, "current", None).unwrap()["workspace"], WS);
    let query =
        snapshot.request(Some(&format!("cmux://workspace/ws_{KEY}")), None, "", None).unwrap();
    assert_eq!(query["workspace"], WS);
    assert!(!query.to_string().contains("private"));
    let tabs = query["tabs"].as_array().unwrap();
    let row =
        crate::workspace_roster::resolve_tab("tab_44444444444444444444444444444444", tabs, &[])
            .unwrap()
            .unwrap();
    assert_eq!(row.agent_link.as_deref(), Some("cmux://agent/gemini/current"));
    assert_eq!(row.state, "live");
}

#[test]
fn who_filters_the_same_roster_for_text_and_json() -> Result<()> {
    let link = format!("cmux-nightly://workspace/{WS}");
    let cli = Cli::try_parse_from([
        "cmux",
        "who",
        "--workspace",
        &link,
        "--harness",
        "antigravity",
        "--model",
        "Gemini",
        "--failed",
        "--json",
    ])?;
    let Some(Command::Who(args)) = cli.command else { bail!("expected who") };
    assert_eq!(args.workspace.as_deref(), Some(link.as_str()));
    assert!(cli.json);
    let mut answer = json!({"workspace": WS, "sessions": [
        {"session": null, "state": "unknown"},
        {"session":"other", "harness":"gemini", "model":"gemini-pro", "lane_state":"failed"},
        {"session":"active", "harness":"antigravity", "model":"gemini-pro", "lane_state":"working"},
        {"session":"other-model", "harness":"antigravity", "model":"other", "lane_state":"failed"},
        {"session":"target", "name":"review", "harness":"antigravity", "model":"gemini-pro",
         "status":"ready", "state":"live", "lane_state":"failed", "failure":"quota",
         "resets_at": 1735689600000_u64}
    ]});
    args.filter(&mut answer);
    assert_eq!(answer["workspace"], WS);
    assert_eq!(answer["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(answer["sessions"][0]["session"], "target");
    let line = text(&answer);
    assert_eq!(line.lines().count(), 1);
    for part in ["review", "target", "gemini-pro", "failed", "quota", "2025-01-01T00:00:00Z"] {
        assert!(line.contains(part), "{part} missing from {line}");
    }
    Ok(())
}

#[test]
fn who_never_reports_no_failures_when_the_daemon_lacks_turn_status() -> Result<()> {
    let cli = Cli::try_parse_from(["cmux", "who", "--failed"])?;
    let Some(Command::Who(args)) = cli.command else { bail!("expected who") };
    for state in ["live", "idle"] {
        let mut answer = json!({"sessions": [{"session":"s", "state":state, "harness":"gemini"}]});
        args.filter(&mut answer);
        assert_eq!(answer["skipped_missing_details"], 1);
        assert!(text(&answer).contains("Skipped"));
    }
    let mut healthy = json!({"sessions": [{"session":"s", "state":"live", "lane_state":"done"}]});
    args.filter(&mut healthy);
    assert_eq!(healthy["sessions"], json!([]));
    assert_eq!(text(&healthy), "No agents match these filters.\n");
    Ok(())
}

#[test]
fn who_reports_partial_results_only_for_chats_that_could_match() -> Result<()> {
    let cli = Cli::try_parse_from(["cmux", "who", "--harness", "fake", "--failed"])?;
    let Some(Command::Who(args)) = cli.command else { bail!("expected who") };
    let mut answer = json!({"sessions": [
        {"session":"other", "harness":"other", "status":"idle"},
        {"session":"maybe", "harness":"fake", "status":"ready"},
        {"session":"target", "acp_session":"engine-id", "harness":"fake", "lane_state":"failed"}
    ]});
    args.filter(&mut answer);
    assert_eq!(answer["skipped_missing_details"], 1);
    assert_eq!(answer["sessions"].as_array().unwrap().len(), 1);
    let result = text(&answer);
    assert!(result.contains("acp_session=engine-id"));
    assert!(result.contains("Skipped"));
    Ok(())
}

#[test]
fn who_failed_includes_a_settled_failure_with_a_working_lane() -> Result<()> {
    let cli = Cli::try_parse_from(["cmux", "who", "--failed"])?;
    let Some(Command::Who(args)) = cli.command else { bail!("expected who") };
    let mut answer = json!({"sessions":[
        {"session":"stopped", "lane_state":"working", "failed_turn_at":1000, "failure":"quota"},
        {"session":"active", "lane_state":"working"}
    ]});
    args.filter(&mut answer);
    assert_eq!(answer["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(answer["sessions"][0]["session"], "stopped");
    assert!(text(&answer).contains("last_turn=failed"));
    Ok(())
}
