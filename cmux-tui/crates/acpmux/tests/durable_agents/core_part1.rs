use super::*;

/// A Claude Code host whose kind answer comes after the daemon's budget: on a loaded Mac it sits
/// behind a replay the inbound loop did not drain in time (`ACPMUX_TEST_HOST_KIND_LATE` stands
/// for that, with no load). The answer still decides Ctrl-B when it comes. Before, the
/// late answer was dropped and the chat, whose profile reads as ACP, hid Ctrl-B until its next
/// prompt (the full-run failure of the long-backlog test below on a loaded gate host).
#[tokio::test]
async fn a_claude_host_that_answers_its_kind_late_still_shows_ctrl_b() {
    let mut daemon = Daemon::claude_router("kind-late", &[]);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "fg-shell"}]}),
        )
        .await;
    daemon.wait_event(&session, "the foreground shell", |e| {
        e["msg"]["params"]["update"]["toolCallId"] == "toolu_fg"
    });
    daemon.sigterm();
    drop(client);
    forget_agent_and_set_router_kind(&daemon, &session, "acp");
    daemon.env.push(("ACPMUX_TEST_HOST_KIND_LATE".into(), "1".into()));
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    until_backgrounds_work(&daemon, &session, "the host's late kind answer was dropped").await;
    let mut rpc = daemon.rpc().await;
    let moved = rpc.call("_acpmux/process/background", json!({"sessionId": session})).await;
    assert_eq!(moved, json!({"backgrounded": true}));
}

/// A Claude Code host that streamed a long backlog while no daemon ran: the next daemon adopts it,
/// its state query answers, and the chat still moves its work. Asked before the session read the
/// replay, the query's answer sat behind 8,000 entries nothing drained and adoption waited out the
/// query's 5 s budget. The chat has no saved agent and its profile reads as ACP here, so only that
/// answer can say the host runs Claude Code: a query that timed out leaves Ctrl-B hidden.
#[tokio::test]
async fn a_claude_host_with_a_long_backlog_is_adopted_and_its_state_query_answers() {
    let gate_dir = flood_gate_dir("bg-flood");
    let gate = gate_dir.join("gate");
    let gate_env = gate.to_string_lossy().into_owned();
    let mut daemon = Daemon::claude_router("bg-flood", &[("FAKE_CLAUDE_FLOOD_GATE", &gate_env)]);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "fg-shell"}]}),
        )
        .await;
    daemon.wait_event(&session, "the foreground shell", |e| {
        e["msg"]["params"]["update"]["toolCallId"] == "toolu_fg"
    });

    daemon.sigterm();
    drop(client);
    flood_while_down(&gate);
    forget_agent_and_set_router_kind(&daemon, &session, "acp");
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;
    // On a loaded Mac the answer comes after the daemon's budget: it decides when it comes.
    until_backgrounds_work(&daemon, &session, "the adopted host's state query went unanswered")
        .await;
    let mut rpc = daemon.rpc().await;
    let moved = rpc.call("_acpmux/process/background", json!({"sessionId": session})).await;
    assert_eq!(moved, json!({"backgrounded": true}));
    daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    let _ = std::fs::remove_dir_all(&gate_dir);
}

/// A prompt that finds an adopted Claude Code chat's link lost reaches its host again
/// (`ensure_child` -> `readopt`, which returns the reattached agent before any start) and the chat
/// still moves its work. Adoption could not tell what the host runs: its state query went
/// unanswered (the host's query-stall seam), the chat had no saved agent and its profile read as
/// ACP, so the chat read `backgroundsWork` false until the reattach asked the host again.
#[tokio::test]
async fn a_reattached_claude_host_still_moves_its_work() {
    // The seam's folder, empty until adoption: the host reads it from its harness's environment.
    let stall_dir =
        std::env::temp_dir().join(format!("amd-bg-reattach-stall-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&stall_dir);
    std::fs::create_dir_all(&stall_dir).unwrap();
    let stall_env = stall_dir.to_string_lossy().into_owned();
    let mut daemon =
        Daemon::claude_router("bg-reattach", &[("ACPMUX_TEST_HOST_QUERY_STALL_DIR", &stall_env)]);
    let session = new_session(&daemon).await;
    let reply = daemon
        .rpc()
        .await
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    daemon.sigterm();
    forget_agent_and_set_router_kind(&daemon, &session, "acp");
    let stall = stall_dir.join("stall-adoption");
    std::fs::write(&stall, b"").unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(!stall.exists(), "adoption never asked the host what it runs");
    assert_eq!(
        backgrounds_work(&daemon, &session).await,
        false,
        "adoption learned what the host runs: the reattach below proves nothing"
    );
    // The profile is Claude Code's again (a later config edit); nothing reads it before the reattach.
    set_router_kind(&daemon, "claude-stdio");
    daemon.rpc().await.call("_acpmux/reload_config", json!({})).await;

    // Another owner takes the host over, which closes the daemon's link.
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid;
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    // Let the daemon's reader see the closed link (a test-only fixed wait).
    tokio::time::sleep(Duration::from_millis(300)).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "fg-shell"}]}),
        )
        .await;
    daemon.wait_event(&session, "the foreground shell", |e| {
        e["msg"]["params"]["update"]["toolCallId"] == "toolu_fg"
    });
    // The same agent, reached again: no second host started.
    let starts = daemon.events(&session).iter().filter(|e| e["kind"] == "host_started").count();
    assert_eq!(starts, 1, "the prompt started a new agent instead of reattaching");
    let now: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    assert_eq!(now.harness_pid, harness_pid, "a second agent replaced the live one");
    assert_eq!(backgrounds_work(&daemon, &session).await, true, "the reattached chat hides Ctrl-B");
    let mut rpc = daemon.rpc().await;
    let moved = rpc.call("_acpmux/process/background", json!({"sessionId": session})).await;
    assert_eq!(moved, json!({"backgrounded": true}));
    let _ = std::fs::remove_dir_all(&stall_dir);
}

#[tokio::test]
async fn permission_prompt_survives_a_daemon_upgrade_restart_and_reaches_the_agent() {
    let mut daemon = Daemon::new("perm", "ask");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "ask: deploy"}]}),
        )
        .await;
    let asked =
        daemon.wait_event(&session, "permission_request", |e| e["kind"] == "permission_request");
    let permission_id = asked["msg"]["permissionId"].as_str().unwrap().to_owned();
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    // An update stops the daemon with SIGTERM: agents are handed off, not
    // ended, and the prompt is not cancelled.
    daemon.sigterm();
    drop(client);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    assert!(
        !daemon.events(&session).iter().any(|e| e["kind"] == "permission_decision"),
        "SIGTERM answered the permission prompt"
    );

    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    // The adopted prompt is pending again once the new run records its new
    // nonce (`permission_reissued`); an answer before that finds no prompt.
    daemon.wait_event(&session, "permission_reissued", |e| {
        e["kind"] == "permission_reissued" && e["msg"]["permissionId"] == json!(permission_id)
    });
    let mut rpc = daemon.rpc().await;
    // A deny: this plain socket client is not the person (`hub/person.rs`),
    // and the answer still reaches the adopted agent.
    rpc.call(
        "_acpmux/permission_respond",
        json!({"sessionId": session, "permissionId": permission_id, "optionId": "no"}),
    )
    .await;
    daemon.wait_event(&session, "the agent's answer", |e| chunk(e, "chose no"));
    let result = daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{:#}", json!(daemon.events(&session)));
}

/// Starts a turn that waits on a FIFO; returns the session and its host record.
pub(super) async fn gated_turn(daemon: &Daemon) -> (String, Value, Rpc) {
    let session = new_session(daemon).await;
    let gate = daemon.home.join(format!("gate-{session}"));
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let host = daemon.host_record(&session);
    (session, host, client)
}

/// "Quit Everything" in the app (plans/cmux-next/quit-persistence.md 4.3): `_acpmux/shutdown
/// {endAgents: true}` ends every hosted agent and its host, records the turn in progress as
/// cancelled, and the next daemon adopts nothing.
#[tokio::test]
async fn shutdown_with_end_agents_ends_hosted_agents_and_records_the_cancelled_turn() {
    let mut daemon = Daemon::new("endq", "approve-all");
    let (session, host, client) = gated_turn(&daemon).await;
    let harness_pid = host["harness_pid"].as_i64().unwrap();
    let host_pid = host["host_pid"].as_i64().unwrap();

    let reply = daemon.rpc().await.call("_acpmux/shutdown", json!({"endAgents": true})).await;
    assert_eq!(reply["endAgents"], true, "{reply}");
    daemon.wait_exit();
    drop(client);
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the agent outlived Quit Everything"
    );
    assert!(
        gone_within(host_pid, Duration::from_secs(10)),
        "the agent host outlived Quit Everything"
    );
    let results: Vec<Value> =
        daemon.events(&session).into_iter().filter(|e| e["kind"] == "turn_result").collect();
    assert_eq!(results.len(), 1, "one result for the cancelled turn: {results:#?}");
    assert_eq!(results[0]["msg"]["status"], "cancelled", "{results:#?}");
    assert_eq!(results[0]["msg"]["detail"], "quit", "{results:#?}");

    daemon.start();
    let summary = daemon.rpc().await.call("_acpmux/sessions", json!({})).await;
    let entry = summary["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session.as_str())
        .cloned()
        .expect("the session is kept, resumable");
    assert_eq!(entry["status"], "idle", "{entry}");
    assert!(
        !daemon.events(&session).iter().any(|e| e["kind"] == "host_adopted"),
        "a host survived Quit Everything and was adopted"
    );
    assert_eq!(
        daemon.events(&session).iter().filter(|e| e["kind"] == "turn_result").count(),
        1,
        "the restart settled the cancelled turn again"
    );
}

/// `acpmux daemon shutdown` as the CLI runs it, against this daemon.
pub(super) fn cli_shutdown(daemon: &Daemon, extra: &[&str]) -> std::process::Output {
    daemon_env::acpmux(&daemon.home)
        .args(["daemon", "shutdown"])
        .args(extra)
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .output()
        .expect("run acpmux daemon shutdown")
}

/// `acpmux daemon shutdown --end-agents` does what its help says: it stops the daemon and every
/// agent process, hosted agents and their hosts included. On a multi-host setup (2026-10-06) it reported
/// success against the brain's acpmux and left the "rollback-throwaway" session's agent host
/// running.
#[tokio::test]
async fn the_cli_shutdown_with_end_agents_ends_every_agent_and_its_host() {
    let mut daemon = Daemon::new("clis", "approve-all");
    let (_session, host, client) = gated_turn(&daemon).await;
    let out = cli_shutdown(&daemon, &["--end-agents"]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    daemon.wait_exit();
    drop(client);
    assert!(
        gone_within(host["harness_pid"].as_i64().unwrap(), Duration::from_secs(10)),
        "the agent outlived acpmux daemon shutdown"
    );
    assert!(
        gone_within(host["host_pid"].as_i64().unwrap(), Duration::from_secs(10)),
        "the agent host outlived acpmux daemon shutdown"
    );
}

/// A harness helper that moved into its own session (setsid) is out of reach
/// of the harness group signal; `acpmux daemon shutdown --end-agents` still
/// ends it.
#[tokio::test]
async fn the_cli_shutdown_ends_a_harness_child_that_left_its_group() {
    let helper_file = std::env::temp_dir().join(format!("amd-sid-{}", std::process::id()));
    let _ = std::fs::remove_file(&helper_file);
    let mut daemon = Daemon::with_env(
        "clisid",
        "approve-all",
        &[("FAKE_SETSID_CHILD", helper_file.to_str().unwrap())],
    );
    let (_session, host, client) = gated_turn(&daemon).await;
    // The helper of this session's harness (a model probe's harness starts
    // one too, in its own file).
    let helper_path = format!("{}.{}", helper_file.display(), host["harness_pid"]);
    let helper: i64 = std::fs::read_to_string(&helper_path).unwrap().trim().parse().unwrap();
    let _ = std::fs::remove_file(&helper_path);
    let out = cli_shutdown(&daemon, &["--end-agents"]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    daemon.wait_exit();
    drop(client);
    let gone = gone_within(helper, Duration::from_secs(10));
    if !gone {
        // SAFETY: this test's agent started the helper; end it before failing.
        unsafe { libc::kill(helper as i32, libc::SIGKILL) };
    }
    assert!(gone, "a harness child that left its group outlived acpmux daemon shutdown");
}

/// cx-qryd0 (2026-10-15): a plain `acpmux daemon shutdown` is a
/// restart stop, as the `_acpmux/shutdown` RPC without endAgents: the hosted
/// agent keeps running and the next daemon adopts it. (It ended every agent
/// before, and a proof's clean start ended another job's live agent on a
/// shared machine, cx-ao1gb.)
#[tokio::test]
async fn a_plain_cli_shutdown_keeps_hosted_agents_for_the_next_daemon() {
    let mut daemon = Daemon::new("cliplain", "approve-all");
    let (session, host, client) = gated_turn(&daemon).await;
    let out = cli_shutdown(&daemon, &[]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    daemon.wait_exit();
    drop(client);
    let harness = host["harness_pid"].as_i64().unwrap();
    assert!(alive(harness), "a plain shutdown ended the agent");
    // The next daemon adopts it.
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness), "the agent did not survive the restart");
    // This test started it: end it (and the daemon) explicitly.
    let out = cli_shutdown(&daemon, &["--end-agents"]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    daemon.wait_exit();
    assert!(gone_within(harness, Duration::from_secs(10)), "--end-agents left the agent running");
}

/// What the agent of `session` has in its environment as `name`
/// (the fake agent's `env:` prompt).
pub(super) async fn agent_env(daemon: &Daemon, session: &str, name: &str) -> String {
    let prefix = format!("{name}=");
    let values = || -> Vec<String> {
        daemon
            .events(session)
            .iter()
            .filter_map(|e| e["msg"]["params"]["update"]["content"]["text"].as_str())
            .filter_map(|t| t.strip_prefix(&prefix).map(str::to_owned))
            .collect()
    };
    let before = values().len();
    let mut rpc = daemon.rpc().await;
    rpc.call(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("env: {name}")}]}),
    )
    .await;
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        if let Some(value) = values().get(before) {
            return value.clone();
        }
        assert!(Instant::now() < deadline, "the agent never said {name}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// A connection that presents `token` as session `session`'s caller token,
/// as the cmux-subsessions server and the acpmux CLI inside it do, and its
/// reply to `_acpmux/subsession/list`.
pub(super) async fn list_as(daemon: &Daemon, session: &str, token: &str) -> Value {
    let mut caller = daemon.rpc().await;
    caller
        .call(
            "initialize",
            json!({"protocolVersion": 1,
                   "_meta": {"acpmux": {"callerSession": {"sessionId": session, "token": token}}}}),
        )
        .await;
    caller.reply("_acpmux/subsession/list", json!({})).await
}

/// An app update restarts acpmux; the adopted agent and its MCP servers
/// (cmux-subsessions, cmux) keep the caller token the previous daemon gave
/// them. The new daemon must still know the session by it: on 2026-10-20 a
/// coordinator lost control of its ten sub-sessions after the nightly update,
/// because every sub-session tool was refused with that token.
#[tokio::test]
async fn an_adopted_agent_keeps_its_caller_token_across_an_update_restart() {
    let mut daemon = Daemon::new("callerup", "approve-all");
    let session = new_session(&daemon).await;
    let token = agent_env(&daemon, &session, "ACPMUX_SESSION_TOKEN").await;
    assert_eq!(token.len(), 64, "the agent has no caller token: {token:?}");
    let before = list_as(&daemon, &session, &token).await;
    assert!(before.get("error").is_none(), "the token did not prove its session: {before}");
    let harness = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    daemon.sigterm();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness), "the agent died with the update restart");
    let after = list_as(&daemon, &session, &token).await;
    assert!(
        after.get("error").is_none(),
        "the adopted agent's caller token no longer proves its session: {after}"
    );
    // The token is the session's alone.
    let other = new_session(&daemon).await;
    let borrowed = list_as(&daemon, &other, &token).await;
    assert!(borrowed.get("error").is_some(), "one session's token proved another: {borrowed}");
    // A new agent process has this run's token; the earlier one stops counting.
    let out = daemon_env::acpmux(&daemon.home)
        .args(["session", "restart", &session])
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .output()
        .expect("run acpmux session restart");
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let fresh = agent_env(&daemon, &session, "ACPMUX_SESSION_TOKEN").await;
    assert_ne!(fresh, token, "the restarted agent kept the earlier run's token");
    let stale = list_as(&daemon, &session, &token).await;
    assert!(stale.get("error").is_some(), "the replaced agent's token still proves it: {stale}");
    let current = list_as(&daemon, &session, &fresh).await;
    assert!(current.get("error").is_none(), "the restarted agent's token: {current}");
}

/// A caller token the daemon cannot prove (a host of an older build kept an
/// earlier daemon run's token) is refused with what to do about it, not
/// only "connect with that session's caller token".
#[tokio::test]
async fn an_unproven_caller_token_is_refused_with_how_to_get_a_new_one() {
    let daemon = Daemon::new("callerbad", "approve-all");
    let session = new_session(&daemon).await;
    let refused = list_as(&daemon, &session, &"0".repeat(64)).await;
    let error = &refused["error"];
    assert_eq!(error["data"]["reason"], "subsessions.caller_not_proven", "{refused}");
    // A session this daemon does not have gets no restart advice.
    let unknown = list_as(&daemon, "no-such-session", &"0".repeat(64)).await;
    assert_eq!(unknown["error"]["data"]["reason"], "subsessions.caller_required", "{unknown}");
    let message = error["message"].as_str().unwrap_or_default();
    assert!(
        message.contains(&format!("acpmux session restart {session}")),
        "the refusal does not say how to get a new token: {message}"
    );
    // What it says works: the agent restarts, with a token that proves it.
    let harness = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let out = daemon_env::acpmux(&daemon.home)
        .args(["session", "restart", &session])
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .output()
        .expect("run acpmux session restart");
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "restarted");
    let token = agent_env(&daemon, &session, "ACPMUX_SESSION_TOKEN").await;
    let restarted = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    assert_ne!(restarted, harness, "the agent process did not restart");
    let listed = list_as(&daemon, &session, &token).await;
    assert!(listed.get("error").is_none(), "the restarted agent's token: {listed}");
}

/// The caller token a host recorded for its agent, if any.
pub(super) fn recorded_token(daemon: &Daemon, session: &str) -> Option<String> {
    daemon.host_record(session)["caller_token"].as_str().map(str::to_owned)
}

/// `--keep-agents` stays accepted (a no-op now) for callers that may run an
/// older CLI: hosted agents keep running for the next daemon to adopt.
#[tokio::test]
async fn the_cli_shutdown_with_keep_agents_leaves_hosted_agents_running() {
    let mut daemon = Daemon::new("clik", "approve-all");
    let (_session, host, client) = gated_turn(&daemon).await;
    let out = cli_shutdown(&daemon, &["--keep-agents"]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    daemon.wait_exit();
    drop(client);
    let harness = host["harness_pid"].as_i64().unwrap();
    assert!(alive(harness), "--keep-agents ended the agent");
    // This test started it: end it now that the check is done.
    // SAFETY: the host's own pid from its record; ends this test's agent.
    unsafe { libc::kill(host["host_pid"].as_i64().unwrap() as i32, libc::SIGTERM) };
    assert!(gone_within(harness, Duration::from_secs(10)));
}

/// "Keep Sessions Running" and every other shutdown leave hosted agents
/// running mid-turn for the next daemon.
#[tokio::test]
async fn shutdown_without_end_agents_keeps_hosted_agents_running() {
    let mut daemon = Daemon::new("keepq", "approve-all");
    let (session, host, client) = gated_turn(&daemon).await;
    let harness_pid = host["harness_pid"].as_i64().unwrap();

    let reply = daemon.rpc().await.call("_acpmux/shutdown", json!({})).await;
    assert_ne!(reply["endAgents"], true, "{reply}");
    daemon.wait_exit();
    drop(client);
    assert!(alive(harness_pid), "a plain shutdown ended the agent");
    assert!(
        !daemon.events(&session).iter().any(|e| e["kind"] == "turn_result"),
        "a plain shutdown settled the turn"
    );
}

/// Quit Everything keeps the Home Chief: `keepSessions` names sessions whose
/// hosted agents detach and keep running while every other agent ends.
#[tokio::test]
async fn shutdown_with_end_agents_keeps_the_named_sessions_running() {
    let mut daemon = Daemon::new("keepn", "approve-all");
    let (chief, chief_host, chief_client) = gated_turn(&daemon).await;
    let (other, other_host, other_client) = gated_turn(&daemon).await;

    let reply = daemon
        .rpc()
        .await
        .call("_acpmux/shutdown", json!({"endAgents": true, "keepSessions": [chief]}))
        .await;
    assert_eq!(reply["keptSessions"], 1, "{reply}");
    daemon.wait_exit();
    drop((chief_client, other_client));
    assert!(alive(chief_host["harness_pid"].as_i64().unwrap()), "the kept session's agent ended");
    assert!(
        gone_within(other_host["harness_pid"].as_i64().unwrap(), Duration::from_secs(10)),
        "the other agent outlived Quit Everything"
    );
    assert!(
        !daemon.events(&chief).iter().any(|e| e["kind"] == "turn_result"),
        "the kept session's turn was settled"
    );
    assert!(
        daemon
            .events(&other)
            .iter()
            .any(|e| e["kind"] == "turn_result" && e["msg"]["detail"] == "quit")
    );
}

/// The idle harness exit (one second here) terminates an unused hosted
/// session's agent and its host, and the session resumes on its next
/// prompt; a turn or a permission prompt that an adopted host's recovery
/// rebuilt after a daemon restart is in use, never idle.
pub(super) const IDLE_1S: &[(&str, &str)] = &[("ACPMUX_IDLE_CHILD_SECS", "1")];

#[tokio::test]
async fn an_idle_hosted_agent_is_terminated_and_the_session_resumes() {
    let daemon = Daemon::with_env("idle", "approve-all", IDLE_1S);
    let session = new_session(&daemon).await;
    let record = daemon.host_record(&session);
    let harness_pid = record["harness_pid"].as_i64().unwrap();
    let host_pid = record["host_pid"].as_i64().unwrap();
    assert!(gone_within(harness_pid, Duration::from_secs(20)), "the idle agent kept running");
    // The agent host ends with it, inside the same idle bound, and leaves no record behind.
    assert!(gone_within(host_pid, Duration::from_secs(20)), "the idle agent host kept running");
    let host_file = daemon.home.join("hosts").join(format!("{session}.json"));
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while host_file.exists() && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(!host_file.exists(), "the ended agent host left its record");
    let mut rpc = daemon.rpc().await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "after idle"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let events = daemon.events(&session);
    assert!(events.iter().any(|e| e["kind"] == "resumed"), "the session did not resume");
}

#[tokio::test]
async fn an_adopted_open_turn_is_not_idle() {
    let mut daemon = Daemon::with_env("idleturn", "approve-all", IDLE_1S);
    let (session, host, client) = gated_turn(&daemon).await;
    let harness_pid = host["harness_pid"].as_i64().unwrap();
    daemon.sigkill();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    // No client attached, and three idle periods pass with the turn open.
    std::thread::sleep(Duration::from_secs(3));
    assert!(alive(harness_pid), "the reaper ended an agent with an adopted open turn");
    std::fs::write(daemon.home.join(format!("gate-{session}")), b"go").unwrap();
    let result = daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{result}");
}

#[tokio::test]
async fn a_recovered_permission_prompt_is_not_idle() {
    let mut daemon = Daemon::with_env("idleperm", "ask", IDLE_1S);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "ask: deploy"}]}),
        )
        .await;
    let asked =
        daemon.wait_event(&session, "permission_request", |e| e["kind"] == "permission_request");
    let permission_id = asked["msg"]["permissionId"].as_str().unwrap().to_owned();
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    std::thread::sleep(Duration::from_secs(3));
    assert!(alive(harness_pid), "the reaper ended an agent with a recovered permission prompt");
    let mut rpc = daemon.rpc().await;
    rpc.call(
        "_acpmux/permission_respond",
        json!({"sessionId": session, "permissionId": permission_id, "optionId": "no"}),
    )
    .await;
    let result = daemon.wait_event(&session, "turn_result", |e| e["kind"] == "turn_result");
    assert_eq!(result["msg"]["status"], "completed", "{result}");
}

/// A live host whose link this daemon lost (another owner took the host over
/// and left) must not lock its session: the next prompt reattaches to the
/// same agent instead of failing with "cannot be reached".
#[tokio::test]
async fn a_live_host_with_a_lost_link_is_reattached_not_locked() {
    let daemon = Daemon::new("lost", "approve-all");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]});
    assert_eq!(rpc.call("session/prompt", prompt.clone()).await["stopReason"], "end_turn");
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid.expect("harness pid") as i64;

    // Another owner takes the host over, which closes the daemon's link.
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    // Let the daemon's reader see the closed link (a test-only fixed wait).
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(alive(harness_pid), "the takeover ended the agent");

    let mut rpc = daemon.rpc().await;
    let id = rpc.send("session/prompt", prompt).await;
    let reply = loop {
        let line = tokio::time::timeout(Duration::from_secs(30), rpc.lines.next_line())
            .await
            .expect("daemon answered in time")
            .unwrap()
            .expect("daemon closed the socket");
        let v: Value = serde_json::from_str(&line).unwrap();
        if v.get("id") == Some(&json!(id)) {
            break v;
        }
    };
    assert_eq!(reply["result"]["stopReason"], "end_turn", "the session is locked: {reply}");
    assert!(alive(harness_pid), "a second agent replaced the live one");
}

/// An idle hosted session whose link this daemon lost (another owner took
/// the host over and left) still ends at the idle exit: the reaper ends the
/// unadopted host with its nonce proof instead of sending Terminate over
/// the dead link and leaving the harness running.
#[tokio::test]
async fn an_idle_hosted_agent_with_a_lost_link_is_ended() {
    let daemon = Daemon::with_env("idlelost", "approve-all", &[("ACPMUX_IDLE_CHILD_SECS", "2")]);
    let session = new_session(&daemon).await;
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid.expect("harness pid") as i64;
    // Another owner takes the host over, which closes the daemon's link.
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    assert!(gone_within(harness_pid, Duration::from_secs(20)), "the idle agent kept running");
}

/// A reattach after a lost link is activity: its `host_reattached` record
/// and the prompt restart the idle period, so the reaper does not end the
/// reattached agent at the deadline the session had before the link was lost.
#[tokio::test]
async fn a_reattached_host_restarts_the_idle_period() {
    const IDLE_2S: &[(&str, &str)] = &[("ACPMUX_IDLE_CHILD_SECS", "2")];
    let daemon = Daemon::with_env("reidle", "approve-all", IDLE_2S);
    let session = new_session(&daemon).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]});
    let mut rpc = daemon.rpc().await;
    assert_eq!(rpc.call("session/prompt", prompt.clone()).await["stopReason"], "end_turn");
    drop(rpc);
    let first_activity = std::time::Instant::now();
    let record: acpmux::agent_host::HostRecord =
        serde_json::from_value(daemon.host_record(&session)).unwrap();
    let harness_pid = record.harness_pid.expect("harness pid") as i64;
    match acpmux::agent_host::link::connect(record, 0).await.expect("take over") {
        acpmux::agent_host::link::Connect::Ready(link, _) => drop(link),
        _ => panic!("the host refused a same-build owner"),
    }
    // Test-only fixed waits: well inside the first idle period.
    tokio::time::sleep(Duration::from_millis(1200)).await;
    let mut rpc = daemon.rpc().await;
    assert_eq!(rpc.call("session/prompt", prompt).await["stopReason"], "end_turn");
    drop(rpc);
    assert!(
        daemon.events(&session).iter().any(|e| e["kind"] == "host_reattached"),
        "the lost link was not reattached"
    );
    // Past the deadline the session had before the reattach.
    let past_first_deadline = Duration::from_millis(2600).saturating_sub(first_activity.elapsed());
    tokio::time::sleep(past_first_deadline).await;
    assert!(alive(harness_pid), "the reaper ended the agent at its pre-reattach deadline");
    // The reaper still ends it once the new idle period passes.
    assert!(
        gone_within(harness_pid, Duration::from_secs(20)),
        "the reattached agent was never reaped"
    );
}

/// The person's decision proof (`hub/person.rs` decision_proof, cx-0q7o),
/// written out so the test states the wire contract.
pub(super) fn decision_proof(key: &str, parts: [&str; 5]) -> String {
    use cmux_local_auth::frontend_proof::{hex, hmac_sha256, unhex};
    let key = unhex::<32>(key).unwrap();
    let mut message = b"acpmux-person-decision-v1".to_vec();
    for part in parts {
        message.push(0);
        message.extend_from_slice(part.as_bytes());
    }
    hex(&hmac_sha256(&key, &message))
}

/// cx-0q7o: a prompt the next daemon adopts gets a new decision nonce under
/// the new daemon run. The new nonce and instance are in the log (which the
/// daemon turns into `_acpmux/permission_pending`) and in `_acpmux/info`, a
/// proof made for the old daemon run proves nothing, and a proof for the new
/// one lets a relayed allow reach the adopted agent.
#[tokio::test]
async fn an_adopted_prompt_gets_a_new_decision_nonce_that_a_relayed_allow_can_use() {
    const KEY: &str = "5c0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6";
    let mut daemon = Daemon::keyed("perm-key", "ask", KEY);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "ask: deploy"}]}),
        )
        .await;
    let asked =
        daemon.wait_event(&session, "permission_request", |e| e["kind"] == "permission_request");
    let pid = asked["msg"]["permissionId"].as_str().unwrap().to_owned();
    let old_nonce = asked["msg"]["decisionNonce"].as_str().expect("a decision nonce").to_owned();
    let old_instance = asked["msg"]["personInstance"].as_str().expect("an instance").to_owned();

    daemon.sigterm();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    let again = daemon.wait_event(&session, "permission_reissued", |e| {
        e["kind"] == "permission_reissued" && e["msg"]["permissionId"] == json!(pid)
    });
    let nonce = again["msg"]["decisionNonce"].as_str().expect("a new nonce").to_owned();
    let instance = again["msg"]["personInstance"].as_str().expect("the new run").to_owned();
    assert_ne!(nonce, old_nonce);
    assert_ne!(instance, old_instance);

    let mut relay = daemon.rpc().await;
    let info = relay.call("_acpmux/info", json!({"sessionId": session})).await;
    let listed =
        info["pending"].as_array().unwrap().iter().find(|p| p["permissionId"] == json!(pid));
    let listed = listed.expect("the adopted prompt is listed");
    assert_eq!(listed["decisionNonce"], json!(nonce), "{info}");
    assert_eq!(listed["personInstance"], json!(instance), "{info}");

    let respond = |nonce: &str, proof: &str| {
        json!({"sessionId": session, "permissionId": pid, "optionId": "yes",
               "_meta": {"acpmux": {"decisionNonce": nonce, "personDecision": proof}}})
    };
    let stale = decision_proof(KEY, [&old_instance, &session, &pid, "yes", &old_nonce]);
    let r = relay.reply("_acpmux/permission_respond", respond(&old_nonce, &stale)).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let good = decision_proof(KEY, [&instance, &session, &pid, "yes", &nonce]);
    relay.call("_acpmux/permission_respond", respond(&nonce, &good)).await;
    daemon.wait_event(&session, "the agent's answer", |e| chunk(e, "chose yes"));
}

/// As `gated_turn`, without a host record (none with agent hosts off); returns the gate too.
pub(super) async fn gated_turn_without_host(daemon: &Daemon) -> (String, PathBuf, Rpc) {
    let session = new_session(daemon).await;
    let gate = daemon.home.join(format!("gate-{session}"));
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    (session, gate, client)
}

/// Queues two prompts behind a gated turn, stops the daemon with `stop`,
/// starts it again and checks the queue came back in order, waits for the
/// turn ahead, then runs: a client that resends a queued prompt id gets its
/// real outcome, not `interrupted`. `held`: the agent outlives the daemon, so
/// its turn holds the queue after the restart; a lost agent's queue may start
/// before the attach.
pub(super) async fn queue_survives_restart(daemon: &mut Daemon, stop: fn(&mut Daemon), held: bool) {
    let (session, gate, mut client) = gated_turn_without_host(daemon).await;
    for (id, text) in [("q-1", "first queued"), ("q-2", "second queued")] {
        client
            .send(
                "session/prompt",
                json!({"sessionId": session, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": id}}}),
            )
            .await;
        daemon.wait_event(&session, "queued record", |e| {
            e["kind"] == "queued" && e["msg"]["promptId"] == id
        });
    }

    stop(daemon);
    drop(client);
    // Nothing queued left the queue before the daemon stopped.
    let left = daemon.events(&session).into_iter().filter(|e| {
        matches!(e["kind"].as_str(), Some("dequeued" | "user_message"))
            && e["msg"]["promptId"].as_str().is_some_and(|id| id.starts_with("q-"))
    });
    assert_eq!(left.count(), 0, "a queued prompt left the queue as the daemon stopped");
    daemon.start();

    let mut rpc = daemon.rpc().await;
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 0})).await;
    let queue: Vec<&str> = attached["session"]["queue"]
        .as_array()
        .expect("queue in the attach reply")
        .iter()
        .filter_map(|q| q["promptId"].as_str())
        .collect();
    if held {
        assert_eq!(queue, ["q-1", "q-2"], "the queue did not survive the restart: {attached:#}");
        assert_eq!(attached["session"]["queued"], 2, "{attached:#}");
    } else {
        // The lost turn's continuation goes first (`restart_resume.rs`), then the queue.
        let queue: Vec<&str> = queue.into_iter().skip_while(|id| id.contains("~resume-")).collect();
        assert!(["q-1", "q-2"].ends_with(&queue), "the queue came back out of order: {attached:#}");
    }

    let mut resend = daemon.rpc().await;
    let resent = resend
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "first queued"}], "_meta": {"acpmux": {"promptId": "q-1", "resend": true}}}),
        )
        .await;
    // A hosted agent still waits on the gate; a lost one ignores it.
    let _ = std::fs::OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&gate)
        .and_then(|mut f| std::io::Write::write_all(&mut f, b"go"));

    let reply = loop {
        let line = tokio::time::timeout(Duration::from_secs(30), resend.lines.next_line())
            .await
            .expect("the resent prompt answered in time")
            .unwrap()
            .expect("daemon closed the socket");
        let v: Value = serde_json::from_str(&line).unwrap();
        if v.get("id") == Some(&json!(resent)) {
            break v;
        }
    };
    assert_eq!(reply["result"]["stopReason"], "end_turn", "{reply:#}");

    daemon.wait_event(&session, "the second queued prompt's answer", |e| {
        chunk(e, "echo: second queued")
    });
    let events = daemon.events(&session);
    let order: Vec<&str> = events
        .iter()
        .filter(|e| e["kind"] == "user_message")
        .filter_map(|e| e["msg"]["promptId"].as_str())
        .filter(|id| id.starts_with("q-"))
        .collect();
    assert_eq!(order, ["q-1", "q-2"], "queued prompts ran out of order or twice");
    assert_eq!(events.iter().filter(|e| chunk(e, "echo: first queued")).count(), 1);
}

#[tokio::test]
async fn queued_prompts_survive_a_daemon_crash() {
    let mut daemon = Daemon::new("qcrash", "approve-all");
    queue_survives_restart(&mut daemon, Daemon::sigkill, true).await;
}

#[tokio::test]
async fn queued_prompts_survive_an_update_restart() {
    let mut daemon = Daemon::new("qterm", "approve-all");
    queue_survives_restart(&mut daemon, Daemon::sigterm, true).await;
}

/// A reboot ends the agent with the daemon: the turn in flight is lost, but
/// the prompts queued behind it still run on a new agent.
#[tokio::test]
async fn queued_prompts_survive_when_the_agent_does_not() {
    let mut daemon = Daemon::with_env("qlost", "approve-all", &[("ACPMUX_AGENT_HOSTS", "0")]);
    queue_survives_restart(&mut daemon, Daemon::sigkill, false).await;
}

/// A stop that ends the agent with the daemon (SIGTERM with agent hosts off, as Quit Everything
/// ends agents): the turn ends, and the queued prompts behind it wait for the next daemon instead
/// of starting into a daemon that refuses them.
#[tokio::test]
async fn queued_prompts_survive_a_quit_that_ends_the_agent() {
    let mut daemon = Daemon::with_env("qquit", "approve-all", &[("ACPMUX_AGENT_HOSTS", "0")]);
    queue_survives_restart(&mut daemon, Daemon::sigterm, false).await;
}

/// Two image blocks, and their attachment ids.
pub(super) fn shots() -> Vec<(Value, String)> {
    use base64::Engine;
    [b"first shot".as_slice(), b"second shot".as_slice()]
        .iter()
        .enumerate()
        .map(|(i, bytes)| {
            let data = base64::engine::general_purpose::STANDARD.encode(bytes);
            let block = json!({"type": "image", "mimeType": "image/png", "data": data, "name": format!("shot{i}.png")});
            let id: String =
                <sha2::Sha256 as sha2::Digest>::digest(bytes).iter().map(|b| format!("{b:02x}")).collect();
            (block, id)
        })
        .collect()
}

/// Queues a prompt with two images behind a gated turn, edits it with `edit` (`queue_edit`
/// `update` params) if given, restarts the daemon for an update, and checks the queue that comes
/// back: its row names the images `kept` (indexes into the two), reads them back, and the agent
/// gets them after `text` when the prompt runs.
pub(super) async fn queued_images_survive_restart(
    name: &str,
    edit: Option<Value>,
    text: &str,
    kept: &[usize],
) {
    let mut daemon = Daemon::new(name, "approve-all");
    let (session, gate, mut client) = gated_turn_without_host(&daemon).await;
    let shots = shots();
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "two shots"}, shots[0].0, shots[1].0], "_meta": {"acpmux": {"promptId": "q-img"}}}),
        )
        .await;
    daemon.wait_event(&session, "queued record", |e| {
        e["kind"] == "queued" && e["msg"]["promptId"] == "q-img"
    });
    if let Some(edit) = edit {
        let mut rpc = daemon.rpc().await;
        let mut params = json!({"sessionId": session, "promptId": "q-img", "op": "update"});
        params.as_object_mut().unwrap().extend(edit.as_object().unwrap().clone());
        let edited = rpc.call("_acpmux/queue_edit", params).await;
        assert_eq!(edited["ok"], true, "{edited}");
        drop(rpc);
    }

    daemon.sigterm();
    drop(client);
    daemon.start();

    let mut rpc = daemon.rpc().await;
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 0})).await;
    let names: Vec<Value> = kept
        .iter()
        .map(
            |&i| json!({"id": shots[i].1, "mimeType": "image/png", "name": format!("shot{i}.png")}),
        )
        .collect();
    assert_eq!(attached["session"]["queue"][0]["prompt"], text, "{attached:#}");
    assert_eq!(attached["session"]["queue"][0]["images"], json!(names), "{attached:#}");
    for &i in kept {
        let read =
            rpc.call("_acpmux/attachment", json!({"sessionId": session, "id": shots[i].1})).await;
        assert_eq!(read["data"], shots[i].0["data"], "{read}");
    }

    let _ = std::fs::OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&gate)
        .and_then(|mut f| std::io::Write::write_all(&mut f, b"go"));
    let images: String = kept.iter().map(|&i| format!(" image:{}", shots[i].1)).collect();
    let echo = format!("echo: {text}{images}");
    daemon.wait_event(&session, "the queued prompt's answer", |e| chunk(e, &echo));
}
