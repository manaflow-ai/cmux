//! Pins today's rule for a read-only shell command under `approve-reads` across a daemon
//! take-over (`hub/permissions.rs` `probe_shell_reads`): the daemon that started an agent judges
//! its `ls` and allows it unasked; the daemon that adopted the same agent does not judge it, and
//! the person is asked.
//!
//! 2026-12-06 19:45 PST: an app update restarted the daemon (`daemon run --take-over`) with about
//! 200 Codex chats at work under `approve-reads`, and they raised 154 cards for `ls`, `cat` and
//! `git log` in five minutes. The probe checks the command against the env the agent was started
//! with, which the daemon keeps in memory only (`Session::launch_env`) and no record holds, so an
//! adopted agent has none. Whether the next daemon may judge it (and from what) is an open trust
//! decision: this test changes only in the PR that records that decision and must not be edited to
//! pass without it.

use super::*;

const READ: &str = "permission-batch: shell-read-only";

fn of_kind(daemon: &Daemon, session: &str, kind: &str) -> Vec<Value> {
    daemon.events(session).into_iter().filter(|e| e["kind"] == kind).collect()
}

fn read_prompt(session: &str) -> Value {
    json!({"sessionId": session, "prompt": [{"type": "text", "text": READ}]})
}

#[tokio::test]
async fn an_adopted_agents_shell_read_is_asked_where_the_starting_daemon_allowed_it() {
    let mut daemon = Daemon::new("adoptread", "approve-reads");
    let session = new_session(&daemon).await;

    // The daemon that started the agent judges its read and allows it unasked.
    let mut rpc = daemon.rpc().await;
    let reply = rpc.call("session/prompt", read_prompt(&session)).await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let auto = of_kind(&daemon, &session, "permission_auto");
    assert_eq!(auto.len(), 1, "{auto:#?}");
    assert_eq!(auto[0]["msg"]["request"]["toolCall"]["rawInput"]["command"], "ls -la");
    assert!(
        auto[0]["msg"]["optionId"].as_str().is_some_and(|o| o.starts_with("yes-")),
        "{auto:#?}"
    );
    assert!(of_kind(&daemon, &session, "permission_request").is_empty());
    let harness = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    drop(rpc);

    // An update's take-over: the same agent, adopted by the next daemon.
    daemon.take_over();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness), "the take-over ended the agent");
    assert_eq!(daemon.host_record(&session)["harness_pid"].as_i64(), Some(harness));

    // The same command from the same agent is now asked.
    let mut rpc = daemon.rpc().await;
    rpc.send("session/prompt", read_prompt(&session)).await;
    let asked =
        daemon.wait_event(&session, "permission_request", |e| e["kind"] == "permission_request");
    assert_eq!(asked["msg"]["request"]["toolCall"]["rawInput"]["command"], "ls -la", "{asked}");
    assert_eq!(of_kind(&daemon, &session, "permission_auto").len(), 1, "judged after adoption");
    assert!(alive(harness), "the adopted agent was replaced before its read was asked");

    // Answered, the turn ends as any asked turn does.
    let permission_id = asked["msg"]["permissionId"].as_str().unwrap();
    let deny = asked["msg"]["request"]["options"]
        .as_array()
        .and_then(|options| options.iter().find(|o| o["kind"] == "reject_once"))
        .and_then(|o| o["optionId"].as_str())
        .expect("a reject option")
        .to_owned();
    daemon
        .rpc()
        .await
        .call(
            "_acpmux/permission_respond",
            json!({"sessionId": session, "permissionId": permission_id, "optionId": deny}),
        )
        .await;
    let ended = daemon.wait_event(&session, "the asked turn's end", |e| {
        e["kind"] == "turn_result" && e["seq"].as_u64() > asked["seq"].as_u64()
    });
    assert_eq!(ended["msg"]["status"], "completed", "{ended}");
}
