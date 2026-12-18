use super::{
    Entry, Message, Orphan, OrphanStep, Pending, TapDir, hello_waits, needs_a_daemon, orphan_step,
};
use std::time::Duration;

/// A host with no controller looks at its agent only once its whole wait passed, ends it
/// (after the census) only when nothing is pending, and otherwise looks again a wait later.
#[test]
fn an_orphaned_host_ends_only_an_idle_agent_after_its_wait() {
    let wait = Duration::from_secs(600);
    let idle = Pending::default();
    assert_eq!(orphan_step(wait, Duration::ZERO, idle), OrphanStep::Wait(wait));
    assert_eq!(
        orphan_step(wait, Duration::from_secs(590), idle),
        OrphanStep::Wait(Duration::from_secs(10))
    );
    assert_eq!(orphan_step(wait, wait, idle), OrphanStep::Census);
    assert_eq!(orphan_step(wait, wait * 5, idle), OrphanStep::Census);
    for busy in [
        Pending { requests: 1, ..idle },
        Pending { unwritten: 1, ..idle },
        Pending { unlogged: 1, ..idle },
        Pending { translator: true, ..idle },
        Pending { subagents: 1, ..idle },
        Pending { connections: 1, ..idle },
    ] {
        assert_eq!(orphan_step(wait, wait * 5, busy), OrphanStep::Wait(wait), "{busy:?}");
    }
}

/// Output no daemon logged keeps the host; stderr, raw taps and the exit do not.
#[test]
fn only_what_a_next_daemon_needs_keeps_an_orphaned_host() {
    let msg = serde_json::json!({"jsonrpc": "2.0", "method": "session/update"});
    assert!(needs_a_daemon(&Entry::In { msg: msg.clone() }));
    assert!(needs_a_daemon(&Entry::Tap { dir: TapDir::Out, msg: msg.clone() }));
    assert!(!needs_a_daemon(&Entry::Tap { dir: TapDir::In, msg }));
    assert!(!needs_a_daemon(&Entry::Err { line: "warn".into() }));
    assert!(!needs_a_daemon(&Entry::Exit { code: Some(0) }));
}

/// A daemon that connects while the host ends its harness waits until the exit entry is in
/// the log, so its log has the exit and it never starts a turn on a dying harness. The waiter
/// task marks the leader reaped before the main loop logs the exit, so "reaped" is not
/// "exit in" (orphan_exit `a_daemon_connecting_while_the_harness_ends_is_told_it_exited`,
/// `last_h` 0, red on base). It never waits past the end's deadline, nor while only a daemon
/// can drain the output the buffer cap holds back after the reap (review of #30897).
#[test]
fn a_hello_during_the_end_waits_for_the_exit_entry() {
    // (exit_in, given_up, reaped_and_held_back) -> waits
    assert!(hello_waits(false, false, false), "reaped or not, the exit is not logged yet");
    assert!(!hello_waits(true, false, false), "the exit is in");
    assert!(!hello_waits(false, true, false), "the end stopped waiting for the exit");
    assert!(!hello_waits(false, false, true), "only a daemon can drain the capped output");
}

/// The wedge of a host whose second blocking thread could not be made: its one blocking
/// thread waits on the harness, so work queued behind it never ran and the event loop stopped
/// (2026-11-06, a host spawned under a review box's `pids.max`). A pool capped at one thread
/// stands in for the failed spawn: the read still happens, on the caller's task.
#[test]
fn work_with_no_blocking_thread_free_runs_inline() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    runtime.block_on(async {
        let (release, held) = std::sync::mpsc::channel::<()>();
        // The harness waiter: holds the only blocking thread until the test ends.
        let waiter = tokio::task::spawn_blocking(move || held.recv().ok());
        tokio::time::sleep(Duration::from_millis(50)).await;
        let read = tokio::time::timeout(
            Duration::from_secs(10),
            super::blocking_or_inline(Duration::from_millis(100), || 7),
        )
        .await;
        assert_eq!(read.ok(), Some(7), "the read waited for a thread that never came");
        release.send(()).unwrap();
        waiter.await.unwrap();
    });
}

#[test]
fn work_runs_on_a_free_blocking_thread() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let main = std::thread::current().id();
    let ran_on = runtime.block_on(super::blocking_or_inline(Duration::from_secs(10), || {
        std::thread::current().id()
    }));
    assert_ne!(ran_on, main, "a free blocking thread takes the work off the event loop");
}

fn session_update_entry(update: serde_json::Value) -> Entry {
    Entry::In {
        msg: serde_json::json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": "s1", "update": update},
        }),
    }
}

fn response_entry(id: i64) -> Entry {
    Entry::In { msg: serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {}}) }
}

#[test]
fn native_acp_subagents_keep_non_claude_orphan_alive_until_terminal_state() {
    let mut orphan = Orphan::default();
    let spawn_a = session_update_entry(serde_json::json!({
        "sessionUpdate": "subagent_spawned",
        "subagentSessionId": "s1/child-a",
        "background": true,
    }));
    let spawn_b = session_update_entry(serde_json::json!({
        "sessionUpdate": "subagent_spawned",
        "subagentSessionId": "s1/child-b",
        "background": true,
    }));

    // Claude translator path (`track_subagents = false`) leaves background tracking to Translator.
    orphan.note_entry(&spawn_a, false);
    assert_eq!(orphan.active_subagent_count(), 0);

    // Non-Claude ACP harness (`codex-acp`, `codex app-server`, etc.) tracks live subagents.
    orphan.note_entry(&spawn_a, true);
    orphan.note_entry(&spawn_b, true);
    assert_eq!(orphan.active_subagent_count(), 2);

    // Running state updates keep the subagent active.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_state_update",
            "subagentSessionId": "s1/child-a",
            "state": "running",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 2);

    // Terminal states remove the finished subagent while leaving siblings active.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_state_update",
            "subagentSessionId": "s1/child-a",
            "state": "completed",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 1);

    // Omitted state defaults to terminal ("completed").
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_state_update",
            "subagentSessionId": "s1/child-b",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 0);
}

#[test]
fn replayed_subagent_updates_during_session_load_do_not_hold_orphan_alive() {
    let mut orphan = Orphan::default();
    orphan.note_request(&Message::Request {
        id: serde_json::json!(1),
        method: "session/load".into(),
        params: Some(serde_json::json!({"sessionId": "s1", "mcpServers": []})),
    });

    // Historical updates replayed during session/load must be ignored.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_spawned",
            "subagentSessionId": "s1/old-child",
        })),
        true,
    );
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_old",
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": "old-conv-1"},
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 0);

    // Once session/load completes, live subagents are tracked normally.
    orphan.note_entry(&response_entry(1), true);
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_spawned",
            "subagentSessionId": "s1/live-child",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 1);
}

#[test]
fn antigravity_invoke_subagent_outlives_parent_turn_and_settles_via_transcript_or_kill() {
    let dir = cmux_unix_socket::short_test_dir("orphan-agy");
    let cid = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
    let log_dir = dir.path().join("brain").join(cid).join(".system_generated/logs");
    std::fs::create_dir_all(&log_dir).unwrap();
    let transcript = log_dir.join("transcript.jsonl");
    let log_uri = format!("file://{}", transcript.display());

    let mut orphan = Orphan::default();
    // Parent starts a prompt turn.
    orphan.note_request(&Message::Request {
        id: serde_json::json!(10),
        method: "session/prompt".into(),
        params: Some(serde_json::json!({})),
    });

    // 1. Background `invoke_subagent` with `conversationId` + `logAbsoluteUri`.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_bg",
            "name": "invoke_subagent",
            "status": "in_progress",
            "rawInput": {"Role": "Auditor", "Prompt": "Audit orphan exit"},
        })),
        true,
    );
    // Follow-up update omits `name` and reports `conversationId` + `logAbsoluteUri`.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_bg",
            "status": "completed",
            "rawOutput": format!(
                "Created the following subagent:\n{{\"conversationId\": \"{cid}\", \"logAbsoluteUri\": \"{log_uri}\"}}"
            ),
        })),
        true,
    );

    // 2. Foreground `invoke_subagent` that completes without a `conversationId` ends immediately.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_fg_done",
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": "done inline",
        })),
        true,
    );

    // 3. In-progress `invoke_subagent` without a `conversationId` is pruned when parent turn ends.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_fg_cut",
            "name": "invoke_subagent",
            "status": "in_progress",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 2);

    // Parent turn completes: `open` becomes empty, foreground call is pruned, background child stays!
    orphan.note_entry(&response_entry(10), true);
    assert_eq!(orphan.active_subagent_count(), 1);

    // Reconcile before transcript exists: child still running.
    let brain_dirs = vec![dir.path().join("brain")];
    orphan.reconcile_agy_with_dirs(&brain_dirs);
    assert_eq!(orphan.active_subagent_count(), 1);

    // Write active steps (still running): child remains active.
    std::fs::write(
        &transcript,
        concat!(
            "{\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"Start\"}\n",
            "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n"
        ),
    )
    .unwrap();
    orphan.reconcile_agy_with_dirs(&brain_dirs);
    assert_eq!(orphan.active_subagent_count(), 1);

    // Append final DONE response with no tool_calls: child settles to 0.
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
        writeln!(
            f,
            "{{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"All done.\"}}"
        )
        .unwrap();
    }
    orphan.reconcile_agy_with_dirs(&brain_dirs);
    assert_eq!(orphan.active_subagent_count(), 0);

    // Follow-up `send_message` targeting `cid` re-activates the child without tripping on old DONE.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_msg",
            "name": "send_message",
            "status": "completed",
            "rawInput": {"Recipient": cid, "Message": "One more check"},
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 1);
    orphan.reconcile_agy_with_dirs(&brain_dirs);
    assert_eq!(orphan.active_subagent_count(), 1, "must not settle on already-read DONE");

    // `manage_subagents` kill settles the targeted child.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_kill",
            "name": "manage_subagents",
            "status": "in_progress",
            "rawInput": {"Action": "kill", "ConversationIds": [cid]},
        })),
        true,
    );
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_kill",
            "status": "completed",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 0);

    // `manage_subagents` kill_all clears every active Antigravity child.
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_bg_2",
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": "235de8d4-e99f-432c-bd00-b727d6e9a828"},
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 1);
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_kill_all",
            "name": "manage_subagents",
            "status": "completed",
            "rawInput": {"Action": "kill_all"},
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 0);
}

#[test]
fn orphan_waits_for_unread_child_activity_but_never_for_an_exited_harness() {
    let dir = cmux_unix_socket::short_test_dir("orphan-tail");
    let log = dir.path().join("transcript.jsonl");
    let mut orphan = Orphan::default();
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call",
            "name": "invoke_subagent",
            "status": "completed",
            "rawOutput": {"conversationId": "child", "logAbsoluteUri": log.to_str().unwrap()},
        })),
        true,
    );
    let done = "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"ok\"}\n";
    let wake = "{\"type\":\"USER_INPUT\",\"content\":\"continue\"}";
    std::fs::write(&log, format!("{done}{wake}")).unwrap();
    orphan.reconcile_agy_with_dirs(&[]);
    assert_eq!(orphan.active_subagent_count(), 1, "unread wake follows old DONE");
    std::fs::write(&log, format!("{done}{wake}\n")).unwrap();
    orphan.reconcile_agy_with_dirs(&[]);
    assert_eq!(orphan.active_subagent_count(), 1);
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_spawned", "subagentSessionId": "native",
        })),
        true,
    );
    orphan.note_entry(
        &session_update_entry(serde_json::json!({
            "sessionUpdate": "subagent_state_update", "subagentSessionId": "native",
            "state": "waiting_for_dependents",
        })),
        true,
    );
    assert_eq!(orphan.active_subagent_count(), 2, "a waiting child has not finished");
    orphan.note_entry(&Entry::Exit { code: None }, true);
    assert_eq!(orphan.active_subagent_count(), 0);
}
