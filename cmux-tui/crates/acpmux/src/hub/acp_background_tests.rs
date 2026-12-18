//! An ACP agent's call still open past its foreground wait is a background command
//! (`acp_background.rs`), as Antigravity's `run_command` reports one: a `tool_call` that declares
//! `WaitMsBeforeAsync`, no update while the command runs on as a task, and one `completed` update
//! with the exit code when it ends (session 01a24a88, 2026-12-06: a 24-minute build).
use super::*;

/// Antigravity's `run_command` call, as `agy acp` 1.5.25 sends it.
fn run_command(call: &str, wait: u64, status: &str) -> Value {
    let input = json!({
        "CommandLine": "scripts/next-dogfood.sh worktrees/aside-shell aside-shell",
        "WaitMsBeforeAsync": wait,
        "toolSummary": "Build and launch aside-shell dev app",
    });
    json!({
        "sessionUpdate": if status == "in_progress" { "tool_call" } else { "tool_call_update" },
        "toolCallId": call,
        "name": "run_command",
        "kind": "execute",
        "status": status,
        "title": "scripts/next-dogfood.sh worktrees/aside-shell aside-shell",
        "args": input,
        "rawInput": input,
    })
}

/// The call's end, with the exit code Antigravity reports.
fn ended(call: &str, wait: u64, code: i64) -> Value {
    let mut update = run_command(call, wait, "completed");
    update["rawOutput"] = json!({"exit_code": code, "output": "Duration: 24m49s"});
    update
}

fn states(updates: &[Value]) -> Vec<(&str, &str)> {
    updates
        .iter()
        .map(|u| (u["toolCallId"].as_str().unwrap(), u["state"].as_str().unwrap()))
        .collect()
}

#[test]
fn a_call_still_open_past_its_wait_runs_in_the_background() {
    let mut followed = AcpBackground::default();
    let (end, arm) = followed.observe(&run_command("build", 5_000, "in_progress"), 1_000, false);
    assert!(end.is_none());
    assert_eq!(arm, Some(1_000 + 5_000 + GRACE_MS), "a timer at the wait's end");
    assert!(followed.tick(1_000 + 5_000 + GRACE_MS - 1).is_empty(), "not before");
    let running = followed.tick(1_000 + 5_000 + GRACE_MS);
    assert_eq!(states(&running), [("build", "running")]);
    let row = &running[0];
    assert_eq!(row["origin"], "auto_backgrounded");
    assert_eq!(row["startedAt"], 1_000, "its clock starts with the call, not the timer");
    assert_eq!(row["stoppable"], false, "no request stops one command");
    assert_eq!(row["command"], "scripts/next-dogfood.sh worktrees/aside-shell aside-shell");
    assert_eq!(row["description"], "Build and launch aside-shell dev app");
    assert!(followed.tick(60_000).is_empty(), "announced once");
    let (end, arm) = followed.observe(&ended("build", 5_000, 65), 1_490_000, false);
    let end = end.expect("its end");
    assert!(arm.is_none());
    assert_eq!(states(std::slice::from_ref(&end)), [("build", "failed")], "a nonzero exit fails");
    assert_eq!(end["exitCode"], 65);
}

#[test]
fn a_call_that_ends_before_its_timer_never_runs_in_the_background() {
    let mut followed = AcpBackground::default();
    followed.observe(&run_command("ls", 5_000, "in_progress"), 1_000, false);
    // Just past its wait, inside the grace: it ended in the foreground.
    assert_eq!(followed.observe(&ended("ls", 5_000, 0), 6_500, false), (None, None));
    assert!(followed.tick(60_000).is_empty());
}

#[test]
fn a_clean_exit_completes_and_a_failed_call_fails() {
    let mut followed = AcpBackground::default();
    followed.observe(&run_command("ok", 500, "in_progress"), 1_000, false);
    followed.observe(&run_command("bad", 500, "in_progress"), 1_001, false);
    let running = followed.tick(5_000);
    assert_eq!(
        states(&running),
        [("ok", "running"), ("bad", "running")],
        "in the order they started"
    );
    let (done, _) = followed.observe(&ended("ok", 500, 0), 6_000, false);
    assert_eq!(done.unwrap()["state"], "completed");
    // A failed call with no exit code.
    let (failed, _) = followed.observe(&run_command("bad", 500, "failed"), 7_000, false);
    assert_eq!(failed.unwrap()["state"], "failed");
}

#[test]
fn after_a_restart_the_end_of_a_call_the_registry_runs_ends_it() {
    let mut followed = AcpBackground::default();
    // This reader knows no calls (a new daemon): the registry still runs the call, and its end
    // need not repeat the call's input.
    let status_only = json!({
        "sessionUpdate": "tool_call_update", "toolCallId": "build", "status": "completed",
    });
    let (end, _) = followed.observe(&status_only, 9_000, true);
    assert_eq!(end.unwrap()["state"], "completed");
    // One the registry does not run is a call that ended in the foreground.
    assert_eq!(followed.observe(&ended("ls", 5_000, 0), 9_000, false), (None, None));
}

#[test]
fn only_an_execute_call_that_declares_its_wait_is_followed() {
    let mut followed = AcpBackground::default();
    // Claude Code's Bash call, as the translator sends it: no wait declared.
    let bash = json!({
        "sessionUpdate": "tool_call", "toolCallId": "toolu_1", "kind": "execute",
        "status": "in_progress", "rawInput": {"command": "sleep 600", "run_in_background": true},
    });
    assert_eq!(followed.observe(&bash, 1_000, false), (None, None));
    // Another kind of tool that happens to name the field.
    let mut other = run_command("mcp", 0, "in_progress");
    other["kind"] = json!("other");
    assert_eq!(followed.observe(&other, 1_000, false), (None, None));
    assert!(followed.tick(900_000).is_empty());
}

/// Through the hub, with the call's own timer: the registry lists the command while it runs and
/// ends it with its call, with the call's start as its own; a call with no declared wait adds no
/// row.
#[tokio::test]
async fn the_registry_lists_the_command_from_its_wait_to_its_end() {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    let params = |update: Value| json!({"sessionId": "agy-session", "update": update});
    let rows = || hub.list_processes(Some(&*session))["processes"].as_array().unwrap().clone();

    let before = crate::store::now_ms();
    hub.acp_background(&session, &params(run_command("build", 0, "in_progress")));
    assert_eq!(hub.running_processes(&session), 0, "not before its wait ends");
    tokio::time::sleep(std::time::Duration::from_millis(GRACE_MS + 300)).await;
    assert_eq!(hub.running_processes(&session), 1, "its timer listed it");
    let listed = rows();
    assert_eq!(listed.len(), 1);
    let row = &listed[0];
    assert_eq!(row["toolCallId"], "build");
    assert_eq!(row["state"], "running");
    assert_eq!(row["origin"], "auto_backgrounded");
    assert_eq!(row["description"], "Build and launch aside-shell dev app");
    assert_eq!(row["stoppable"], false, "the record tells clients: {row}");
    let started = row["startedAt"].as_u64().unwrap();
    assert!(started >= before && started < before + GRACE_MS, "the call's start: {started}");
    assert!(hub.runs_acp_command(&session, "build"));

    hub.acp_background(&session, &params(ended("build", 0, 0)));
    assert_eq!(hub.running_processes(&session), 0);
    let listed = rows();
    assert_eq!(listed.len(), 1, "the end changes the row, no second one");
    assert_eq!(listed[0]["state"], "exited");
    assert_eq!(listed[0]["exitCode"], 0);
    assert_eq!(listed[0]["startedAt"], started);

    let bash = json!({
        "sessionUpdate": "tool_call", "toolCallId": "toolu_1", "kind": "execute",
        "status": "in_progress", "rawInput": {"command": "sleep 600"},
    });
    hub.acp_background(&session, &params(bash));
    hub.acp_background_tick(&session, u64::MAX);
    assert_eq!(rows().len(), 1, "no row for a call with no declared wait");

    // A harness that is gone took its open calls: no timer announces them.
    hub.acp_background(&session, &params(run_command("next", 0, "in_progress")));
    hub.processes_lost(&session, HARNESS_EXIT);
    hub.acp_background_tick(&session, u64::MAX);
    assert_eq!(rows().len(), 1, "a gone harness's call is never listed");
    hub.shutdown_all().await;
}


#[test]
fn pending_permission_does_not_arm_timer_and_cancelled_cleans_up() {
    let mut followed = AcpBackground::default();
    // Waiting on permission: cached without arming a timer.
    let (ev, arm) = followed.observe(&run_command("perm", 5_000, "pending"), 1_000, false);
    assert!(ev.is_none());
    assert!(arm.is_none(), "pending call must not arm background timer");
    assert!(followed.tick(100_000).is_empty(), "pending call never announces as running");

    // Permission granted 30s later with a minimal status-only update: arms from approval time.
    let approved = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "perm",
        "status": "in_progress",
    });
    let (ev, arm) = followed.observe(&approved, 31_000, false);
    assert!(ev.is_none());
    assert_eq!(arm, Some(31_000 + 5_000 + GRACE_MS));
    assert!(followed.tick(31_000 + 5_000 + GRACE_MS - 1).is_empty());
    let running = followed.tick(31_000 + 5_000 + GRACE_MS);
    assert_eq!(states(&running), [("perm", "running")]);
    assert_eq!(running[0]["startedAt"], 31_000);

    // Cancelling an already-running background call ends it as stopped.
    let cancelled = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "perm",
        "status": "cancelled",
    });
    let (ev, arm) = followed.observe(&cancelled, 40_000, false);
    assert!(arm.is_none());
    assert_eq!(ev.expect("stopped update")["state"], "stopped");

    // Denying a pending call drops it silently with no background event.
    followed.observe(&run_command("denied", 5_000, "pending"), 50_000, false);
    let denied = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "denied",
        "status": "canceled",
    });
    assert_eq!(followed.observe(&denied, 52_000, false), (None, None));
    assert!(followed.tick(200_000).is_empty());
}

#[test]
fn async_task_id_handoff_promotes_immediately_and_manage_task_ends_it() {
    let mut followed = AcpBackground::default();
    let (ev, arm) = followed.observe(&run_command("handoff", 10_000, "in_progress"), 1_000, false);
    assert!(ev.is_none());
    assert_eq!(arm, Some(1_000 + 10_000 + GRACE_MS));

    // Antigravity returns early with an async background task receipt (no exit_code).
    let mut receipt = run_command("handoff", 10_000, "completed");
    receipt["content"] = json!([{
        "type": "content",
        "content": {
            "type": "text",
            "text": "Tool is running as a background task with task id: conv-1/task-7\nTask logs are available at: /tmp/task-7.log"
        }
    }]);
    let (ev, arm) = followed.observe(&receipt, 11_000, false);
    assert!(arm.is_none());
    let running = ev.expect("immediate running update on async handoff");
    assert_eq!(running["toolCallId"], "handoff");
    assert_eq!(running["state"], "running");
    assert_eq!(running["taskId"], "conv-1/task-7");
    assert_eq!(running["startedAt"], 1_000);
    assert!(followed.tick(900_000).is_empty(), "announced once");

    // A status check while still running does not end it.
    let still_running = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_status_1",
        "name": "manage_task",
        "status": "completed",
        "rawInput": {"Action": "status", "TaskId": "conv-1/task-7"},
        "content": [{"content": {"type": "text", "text": "Task: conv-1/task-7\nStatus: RUNNING\n"}}]
    });
    assert_eq!(followed.observe(&still_running, 20_000, false), (None, None));

    // A status check reporting completion ends the tracked task with its exit code.
    let status_done = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_status_2",
        "name": "manage_task",
        "status": "completed",
        "rawInput": {"Action": "status", "TaskId": "conv-1/task-7"},
        "content": [{"content": {"type": "text", "text": "Task: conv-1/task-7\nStatus: COMPLETED\nCommand exited with code 2.\n"}}]
    });
    let (ended, _) = followed.observe(&status_done, 30_000, false);
    let ended = ended.expect("manage_task status ends tracked task");
    assert_eq!(ended["toolCallId"], "handoff");
    assert_eq!(ended["state"], "failed");
    assert_eq!(ended["exitCode"], 2);
}

#[test]
fn stdout_mentioning_handoff_marker_with_exit_code_does_not_false_positive() {
    let mut followed = AcpBackground::default();
    followed.observe(&run_command("grep", 10_000, "in_progress"), 1_000, false);
    let mut done = ended("grep", 10_000, 0);
    done["rawOutput"] = json!({
        "exit_code": 0,
        "output": "Tool is running as a background task with task id: fake/task-1"
    });
    // Ended before timer with exit_code 0: foreground completion, never promoted.
    assert_eq!(followed.observe(&done, 2_000, false), (None, None));
    assert!(followed.tick(900_000).is_empty());
}

#[tokio::test]
async fn daemon_restart_recovers_pending_wait_timer_and_manage_task_kill() {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    let params = |update: Value| json!({"sessionId": "agy-session", "update": update});
    let rows = || hub.list_processes(Some(&*session))["processes"].as_array().unwrap().clone();

    // Simulate a call that started 20s ago with a 5s wait before the daemon restarted.
    let started_before_restart = crate::store::now_ms().saturating_sub(20_000);
    let mut folded = AcpBackground::default();
    folded.observe_logged(&params(run_command("overdue", 5_000, "in_progress")), started_before_restart);
    hub.recover_acp_background(&session, folded);

    assert_eq!(hub.running_processes(&session), 1, "overdue call announced immediately on recovery");
    let listed = rows();
    assert_eq!(listed[0]["toolCallId"], "overdue");
    assert_eq!(listed[0]["startedAt"], started_before_restart);

    // Recovering again does not duplicate the already-running process.
    let mut folded_again = AcpBackground::default();
    folded_again.observe_logged(&params(run_command("overdue", 5_000, "in_progress")), started_before_restart);
    hub.recover_acp_background(&session, folded_again);
    assert_eq!(rows().len(), 1);

    // Async TaskId handoff survives in-memory forget (restart) and is still ended by manage_task kill.
    let mut handoff = run_command("bg-handoff", 5_000, "completed");
    handoff["content"] = json!([{
        "content": {"type": "text", "text": "Tool is running as a background task with task id: sess/task-42"}
    }]);
    hub.acp_background(&session, &params(handoff));
    assert_eq!(hub.running_processes(&session), 2);
    // Simulate daemon restart losing in-memory FOLLOWED map.
    forget(&session.id);

    let kill = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": "call_kill_42",
        "name": "manage_task",
        "status": "completed",
        "rawInput": {"Action": "kill", "TaskId": "sess/task-42"},
    });
    hub.acp_background(&session, &params(kill));
    assert_eq!(hub.running_processes(&session), 1, "manage_task kill ended recovered taskId process");
    let killed_row = rows()
        .into_iter()
        .find(|r| r["toolCallId"] == "bg-handoff")
        .expect("bg-handoff row");
    assert_eq!(killed_row["state"], "killed");

    hub.shutdown_all().await;
}
