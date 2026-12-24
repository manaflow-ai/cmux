//! An adopted agent whose host recorded no caller token (an older build's host) restarts once
//! its turn ends, so it gets a token it can prove its session with.

use super::*;

/// A host of an older build records no caller token, so after an update
/// restart its agent cannot prove its session and loses its sub-session
/// tools. The daemon restarts that agent (same conversation) once its turn
/// ends and it is quiet (`restart_unproven`, cmux#58307: an automatic restart
/// waits out `idle.rs` `quiet_respawn`, 30 s, with nothing logged), never during
/// it; an agent whose host kept its token runs on. The quiet period is the
/// integration tests' seam, so the restart is due well inside the 10 s bound.
#[tokio::test]
async fn an_adopted_agent_without_a_recorded_token_restarts_after_its_turn() {
    let mut daemon =
        Daemon::with_env("callerold", "approve-all", &[("ACPMUX_TEST_QUIET_RESPAWN_MS", "300")]);
    let kept = new_session(&daemon).await;
    let kept_token = agent_env(&daemon, &kept, "ACPMUX_SESSION_TOKEN").await;
    let kept_harness = daemon.host_record(&kept)["harness_pid"].as_i64().unwrap();
    let (session, host, client) = gated_turn(&daemon).await;
    let token = recorded_token(&daemon, &session);
    let harness = host["harness_pid"].as_i64().unwrap();

    daemon.sigterm();
    drop(client);
    // What an older host's record looks like: no caller token. An older daemon kept no
    // registry of the tokens it gave out either (`caller_registry.rs`).
    let mut record = host.clone();
    assert!(record.as_object_mut().unwrap().remove("caller_token").is_some());
    let path = daemon.home.join("hosts").join(format!("{session}.json"));
    std::fs::write(&path, record.to_string()).unwrap();
    std::fs::remove_file(daemon.home.join("caller-tokens.json")).unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    daemon.wait_event(&kept, "host_adopted", |e| e["kind"] == "host_adopted");
    std::thread::sleep(Duration::from_millis(500));
    assert!(alive(harness), "the agent was restarted mid-turn");

    std::fs::write(daemon.home.join(format!("gate-{session}")), b"go").unwrap();
    daemon.wait_event(&session, "after-gate chunk", |e| chunk(e, "after-gate"));
    assert!(
        gone_within(harness, Duration::from_secs(10)),
        "the agent without a known caller token was not restarted after its turn"
    );
    let fresh = agent_env(&daemon, &session, "ACPMUX_SESSION_TOKEN").await;
    assert_ne!(Some(fresh.as_str()), token.as_deref(), "it kept the earlier run's token");
    let listed = list_as(&daemon, &session, &fresh).await;
    assert!(listed.get("error").is_none(), "the restarted agent's token: {listed}");
    assert!(alive(kept_harness), "an agent with a known token was restarted");
    let listed = list_as(&daemon, &kept, &kept_token).await;
    assert!(listed.get("error").is_none(), "the kept agent's token: {listed}");
}
