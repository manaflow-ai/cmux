//! Tests for Antigravity (`agy`) subagent lifecycle tracking (`hub/antigravity_subagents`).

use super::parse::{Tracker, open_transcript, valid_session_id};
use super::*;
use crate::agent::Direction;
use crate::config::{Config, StoreMode};
use crate::hub::NewRequest;
use crate::rpc::Message;
use std::collections::BTreeMap;
use std::io::Write as _;
use std::path::Path;

async fn antigravity_chat(agent_sid: &str, gemini_home: &Path) -> (Arc<Hub>, Arc<Session>) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"argv": ["python3", fake]}},
        "defaultHarness": "antigravity",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest {
        harness: Some("antigravity".into()),
        cwd: Some(std::env::temp_dir()),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.family = Some("antigravity".into());
        meta.agent_session_id = Some(agent_sid.to_owned());
    }
    *session.launch_env.lock().unwrap() = Some(BTreeMap::from([(
        "GEMINI_HOME".to_owned(),
        gemini_home.to_string_lossy().into_owned(),
    )]));
    (hub, session)
}

fn transcript_path(gemini_home: &Path, agent_sid: &str) -> PathBuf {
    let dir = gemini_home
        .join("antigravity-cli")
        .join("brain")
        .join(agent_sid)
        .join(".system_generated")
        .join("logs");
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("transcript.jsonl")
}

fn append_jsonl(path: &Path, line: &Value) {
    let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
    writeln!(f, "{}", serde_json::to_string(line).unwrap()).unwrap();
    f.flush().unwrap();
}

fn session_update(update: Value) -> Message {
    Message::Notification {
        method: crate::rpc::method::SESSION_UPDATE.to_owned(),
        params: Some(json!({"sessionId": "parent-sid", "update": update})),
    }
}

fn invoke_update(call_id: &str, role: &str, status: &str) -> Message {
    let input = json!({"Prompt": format!("Do work for {role}"), "Role": role, "TypeName": "self"});
    session_update(json!({
        "sessionUpdate": if status == "in_progress" { "tool_call" } else { "tool_call_update" },
        "toolCallId": call_id,
        "name": "invoke_subagent",
        "title": "Run invoke_subagent",
        "kind": "other",
        "status": status,
        "args": input,
        "rawInput": input,
    }))
}

fn state_updates(hub: &Hub, session: &Session) -> Vec<Value> {
    hub.events(&session.id, 0, 256)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "subagent_state_update")
        .filter_map(|e| e.msg.pointer("/params/_meta/acpmux/subagents/0").cloned())
        .collect()
}

/// Exact repro of the 2026-12-01 incident (`01a230f2`): two parallel Antigravity subagents start,
/// the second crashes with HTTP 404 while the first keeps working, then the first reports back.
#[tokio::test]
async fn parallel_antigravity_subagents_report_crash_and_completion_live() {
    let tmp = tempfile::tempdir().unwrap();
    let sid = "f8f17055-7e1f-4fbb-9e69-fec918b0497f";
    let tpath = transcript_path(tmp.path(), sid);
    let (hub, session) = antigravity_chat(sid, tmp.path()).await;
    let tap = hub.session_tap(&session);

    let now_ts = now_iso_utc();
    tap(
        Direction::In,
        &invoke_update("call_a", "Platform Multi-Shape Spare Engineer", "in_progress"),
        None,
    );
    tap(
        Direction::In,
        &invoke_update("call_b", "Composer Size Pre-Warm Engineer", "in_progress"),
        None,
    );
    assert_eq!(session.subagents.lock().unwrap().running_count(), 2);

    append_jsonl(
        &tpath,
        &json!({
            "step_index": 457,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": now_ts,
            "content": "Created At: 2026-12-01T02:35:29-08:00\nCreated the following subagent:\n{\n  \"conversationId\":  \"00271195-95a3-4449-b187-9cbd7282bf0d\",\n  \"logAbsoluteUri\":  \"file:///tmp/a.jsonl\"\n}\nThe subagent will send you a message."
        }),
    );
    append_jsonl(
        &tpath,
        &json!({
            "step_index": 458,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": now_ts,
            "content": "Created At: 2026-12-01T02:35:39-08:00\nCreated the following subagent:\n{\n  \"conversationId\":  \"9f45c248-cb2f-44a4-873b-53964132efdf\",\n  \"logAbsoluteUri\":  \"file:///tmp/b.jsonl\"\n}\nThe subagent will send you a message."
        }),
    );
    tap(
        Direction::In,
        &invoke_update("call_a", "Platform Multi-Shape Spare Engineer", "completed"),
        None,
    );
    tap(
        Direction::In,
        &invoke_update("call_b", "Composer Size Pre-Warm Engineer", "completed"),
        None,
    );
    assert_eq!(session.subagents.lock().unwrap().running_count(), 2);

    append_jsonl(
        &tpath,
        &json!({
            "step_index": 460,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-01T10:41:23Z",
            "content": "The following is a <SYSTEM_MESSAGE>\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:41:23Z sender=system priority=MESSAGE_PRIORITY_HIGH content=The subagent Composer Size Pre-Warm Engineer (self) with id \"9f45c248-cb2f-44a4-873b-53964132efdf\" encountered an error and has either stopped or failed to start execution: NOT_FOUND (code 404): Requested entity was not found.\n</SYSTEM_MESSAGE>"
        }),
    );
    hub.sync_antigravity_subagents(&session, true);

    assert_eq!(session.subagents.lock().unwrap().running_count(), 1);
    let updates = state_updates(&hub, &session);
    assert_eq!(updates.len(), 1, "{updates:?}");
    assert_eq!(updates[0]["id"], json!("call_b"));
    assert_eq!(updates[0]["state"], json!("failed"));
    assert_eq!(updates[0]["agentId"], json!("9f45c248-cb2f-44a4-873b-53964132efdf"));
    assert_eq!(updates[0]["error"], json!("NOT_FOUND (code 404): Requested entity was not found."));
    assert_eq!(updates[0]["task"], json!("Composer Size Pre-Warm Engineer"));
    assert_eq!(
        updates[0]["endedAt"],
        json!(crate::clock_text::rfc3339_ms("2026-12-01T10:41:23Z").unwrap())
    );
    assert!(updates[0].get("recovered").is_none(), "live update is not recovered: {updates:?}");

    append_jsonl(
        &tpath,
        &json!({
            "step_index": 490,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-01T10:45:10Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:45:10Z sender=00271195-95a3-4449-b187-9cbd7282bf0d priority=MESSAGE_PRIORITY_HIGH content=Implemented primary + secondary warm spares and pushed branch.\n</SYSTEM_MESSAGE>"
        }),
    );
    hub.sync_antigravity_subagents(&session, true);

    assert_eq!(session.subagents.lock().unwrap().running_count(), 0);
    let updates = state_updates(&hub, &session);
    assert_eq!(updates.len(), 2, "{updates:?}");
    assert_eq!(updates[1]["id"], json!("call_a"));
    assert_eq!(updates[1]["state"], json!("completed"));
    assert_eq!(updates[1]["agentId"], json!("00271195-95a3-4449-b187-9cbd7282bf0d"));
    assert_eq!(
        updates[1]["lastMessage"],
        json!("Implemented primary + secondary warm spares and pushed branch.")
    );

    hub.shutdown_all().await;
}

/// `manage_subagents` `list` snapshots cross-link unpaired calls by role (ignoring stale entries
/// from earlier turns) and reconcile `errored` -> `failed` and `idle` -> `completed`.
#[tokio::test]
async fn manage_subagents_list_reconciles_errored_and_idle_states() {
    let tmp = tempfile::tempdir().unwrap();
    let sid = "list-reconcile-session";
    let tpath = transcript_path(tmp.path(), sid);
    let homes = vec![tmp.path().to_path_buf()];
    let (hub, session) = antigravity_chat(sid, tmp.path()).await;

    let t0 = crate::clock_text::rfc3339_ms("2026-12-01T10:35:00Z").unwrap();
    {
        let mut tree = session.subagents.lock().unwrap();
        let mut p1 = json!({"sessionId": sid, "update": {
            "sessionUpdate": "tool_call", "toolCallId": "call_1", "name": "invoke_subagent",
            "status": "in_progress", "rawInput": {"Role": "Reviewer", "TypeName": "research", "Prompt": "Review"}
        }});
        tree.annotate_live(&mut p1, true);
        let mut p2 = json!({"sessionId": sid, "update": {
            "sessionUpdate": "tool_call", "toolCallId": "call_2", "name": "invoke_subagent",
            "status": "in_progress", "rawInput": {"Role": "Builder", "TypeName": "self", "Prompt": "Build"}
        }});
        tree.annotate_live(&mut p2, true);
    }
    {
        let mut map = trackers().lock().unwrap();
        let tracker = map.entry(session.id.clone()).or_default();
        tracker.observe_tool_call(
            &json!({"sessionUpdate": "tool_call", "toolCallId": "call_1", "name": "invoke_subagent",
                "status": "in_progress", "rawInput": {"Role": "Reviewer"}}),
            t0,
        );
        tracker.observe_tool_call(
            &json!({"sessionUpdate": "tool_call", "toolCallId": "call_2", "name": "invoke_subagent",
                "status": "in_progress", "rawInput": {"Role": "Builder"}}),
            t0,
        );
    }

    append_jsonl(
        &tpath,
        &json!({
            "step_index": 504,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-01T10:41:32Z",
            "content": "You have 3 active subagent(s):\n[{\"role\":\"Reviewer\",\"type\":\"research\",\"conversationId\":\"old-reviewer\",\"state\":\"idle\",\"lastStepTime\":\"2026-12-01T10:05:00Z\"},{\"role\":\"Reviewer\",\"type\":\"research\",\"conversationId\":\"new-reviewer\",\"state\":\"idle\",\"lastStepTime\":\"2026-12-01T10:40:00Z\"},{\"role\":\"Builder\",\"type\":\"self\",\"conversationId\":\"new-builder\",\"state\":\"errored\",\"stateDetail\":\"HTTP 404\",\"lastStepTime\":\"2026-12-01T10:41:23Z\"}]"
        }),
    );

    hub.sync_antigravity_subagents_with_homes(&session, &homes, true, t0 + 10_000);
    let updates = state_updates(&hub, &session);
    assert_eq!(updates.len(), 2, "{updates:?}");
    assert_eq!(updates[0]["id"], json!("call_1"));
    assert_eq!(updates[0]["state"], json!("completed"));
    assert_eq!(updates[0]["agentId"], json!("new-reviewer"));
    assert_eq!(updates[1]["id"], json!("call_2"));
    assert_eq!(updates[1]["state"], json!("failed"));
    assert_eq!(updates[1]["agentId"], json!("new-builder"));
    assert_eq!(updates[1]["error"], json!("HTTP 404"));
    assert_eq!(session.subagents.lock().unwrap().running_count(), 0);

    hub.shutdown_all().await;
}

/// `send_message` revives a completed Antigravity subagent back to `running`, while
/// `manage_subagents` `kill` and force-cancel system notices mark running subagents `cancelled`.
#[tokio::test]
async fn send_message_revives_and_kill_or_force_cancel_marks_cancelled() {
    let tmp = tempfile::tempdir().unwrap();
    let sid = "revive-and-cancel";
    let tpath = transcript_path(tmp.path(), sid);
    let homes = vec![tmp.path().to_path_buf()];
    let (hub, session) = antigravity_chat(sid, tmp.path()).await;
    let tap = hub.session_tap(&session);

    let now_ts = now_iso_utc();
    tap(Direction::In, &invoke_update("call_1", "Helper One", "in_progress"), None);
    tap(Direction::In, &invoke_update("call_2", "Helper Two", "in_progress"), None);
    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": now_ts,
            "content": "Created the following subagent:\n{\"conversationId\": \"cid-1\"}"}),
    );
    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": now_ts,
            "content": "Created the following subagent:\n{\"conversationId\": \"cid-2\"}"}),
    );
    hub.sync_antigravity_subagents_with_homes(&session, &homes, true, crate::store::now_ms());

    append_jsonl(
        &tpath,
        &json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": now_ts,
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:40:00Z sender=cid-1 priority=MESSAGE_PRIORITY_HIGH content=First pass done\n</SYSTEM_MESSAGE>"}),
    );
    hub.sync_antigravity_subagents_with_homes(&session, &homes, true, crate::store::now_ms());
    assert_eq!(session.subagents.lock().unwrap().running_count(), 1);

    tap(
        Direction::In,
        &session_update(json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_send",
            "name": "send_message",
            "status": "in_progress",
            "rawInput": {"Recipient": "cid-1", "Message": "Now fix the lint error"}
        })),
        None,
    );
    assert_eq!(session.subagents.lock().unwrap().running_count(), 2);

    tap(
        Direction::In,
        &session_update(json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_kill",
            "name": "manage_subagents",
            "status": "completed",
            "rawInput": {"Action": "kill", "ConversationIds": ["cid-2"]}
        })),
        None,
    );
    assert_eq!(session.subagents.lock().unwrap().running_count(), 1);

    append_jsonl(
        &tpath,
        &json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": now_ts,
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:46:36Z sender=system priority=MESSAGE_PRIORITY_LOW content=[Notice] All your subagents and background tasks have been stopped due to user force cancellation.\n</SYSTEM_MESSAGE>"}),
    );
    hub.sync_antigravity_subagents_with_homes(&session, &homes, true, crate::store::now_ms());
    assert_eq!(session.subagents.lock().unwrap().running_count(), 0);

    let states: Vec<(String, String)> = state_updates(&hub, &session)
        .into_iter()
        .map(|u| (u["id"].as_str().unwrap().to_owned(), u["state"].as_str().unwrap().to_owned()))
        .collect();
    assert_eq!(
        states,
        vec![
            ("call_1".into(), "completed".into()),
            ("call_1".into(), "running".into()),
            ("call_2".into(), "cancelled".into()),
            ("call_1".into(), "cancelled".into()),
        ]
    );

    hub.shutdown_all().await;
}

/// Out-of-order parallel spawns self-heal when an error or listing identifies the actual role.
#[test]
fn out_of_order_parallel_spawns_reconcile_by_role() {
    let tmp = tempfile::tempdir().unwrap();
    let sid = "reconcile-role";
    let tpath = transcript_path(tmp.path(), sid);
    let homes = vec![tmp.path().to_path_buf()];
    let mut tracker = Tracker::default();
    let t0 = crate::clock_text::rfc3339_ms("2026-12-01T10:35:00Z").unwrap();

    tracker.observe_tool_call(
        &json!({"sessionUpdate": "tool_call", "toolCallId": "call_a", "name": "invoke_subagent",
            "status": "in_progress", "rawInput": {"Role": "Role A"}}),
        t0,
    );
    tracker.observe_tool_call(
        &json!({"sessionUpdate": "tool_call", "toolCallId": "call_b", "name": "invoke_subagent",
            "status": "in_progress", "rawInput": {"Role": "Role B"}}),
        t0,
    );

    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": "2026-12-01T10:35:05Z",
            "content": "Created the following subagent:\n{\"conversationId\": \"cid-b\"}"}),
    );
    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": "2026-12-01T10:35:06Z",
            "content": "Created the following subagent:\n{\"conversationId\": \"cid-a\"}"}),
    );
    assert!(tracker.sync_with_homes(sid, &homes, true, t0 + 6_000).is_empty());

    append_jsonl(
        &tpath,
        &json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": "2026-12-01T10:36:00Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:36:00Z sender=system priority=MESSAGE_PRIORITY_HIGH content=The subagent Role B (self) with id \"cid-b\" encountered an error and has either stopped or failed to start execution: boom\n</SYSTEM_MESSAGE>"}),
    );
    let changes = tracker.sync_with_homes(sid, &homes, true, t0 + 60_000);
    assert_eq!(changes.len(), 1, "{changes:?}");
    assert_eq!(changes[0].call_id, "call_b");
    assert_eq!(changes[0].state, "failed");
    assert_eq!(changes[0].error.as_deref(), Some("boom"));

    append_jsonl(
        &tpath,
        &json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": "2026-12-01T10:37:00Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:37:00Z sender=cid-a priority=MESSAGE_PRIORITY_HIGH content=Role A done\n</SYSTEM_MESSAGE>"}),
    );
    let changes = tracker.sync_with_homes(sid, &homes, true, t0 + 120_000);
    assert_eq!(changes.len(), 1, "{changes:?}");
    assert_eq!(changes[0].call_id, "call_a");
    assert_eq!(changes[0].state, "completed");
}

/// Partial JSONL lines are held until the newline lands, and historical spawns before the pending
/// call started are ignored.
#[test]
fn partial_lines_and_historical_spawns_are_handled_safely() {
    let tmp = tempfile::tempdir().unwrap();
    let sid = "partial-and-history";
    let tpath = transcript_path(tmp.path(), sid);
    let homes = vec![tmp.path().to_path_buf()];

    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": "2026-12-01T09:00:00Z",
            "content": "Created the following subagent:\n{\"conversationId\": \"old-cid\"}"}),
    );

    let mut tracker = Tracker::default();
    let t0 = crate::clock_text::rfc3339_ms("2026-12-01T10:35:00Z").unwrap();
    tracker.observe_tool_call(
        &json!({"sessionUpdate": "tool_call", "toolCallId": "call_new", "name": "invoke_subagent",
            "status": "in_progress", "rawInput": {"Role": "New Helper"}}),
        t0,
    );
    assert!(tracker.sync_with_homes(sid, &homes, true, t0 + 1_000).is_empty());
    assert!(!tracker.conv_to_call.contains_key("old-cid"));

    append_jsonl(
        &tpath,
        &json!({"type": "GENERIC", "status": "DONE", "created_at": "2026-12-01T10:35:02Z",
            "content": "Created the following subagent:\n{\"conversationId\": \"new-cid\"}"}),
    );
    assert!(tracker.sync_with_homes(sid, &homes, true, t0 + 2_000).is_empty());
    assert_eq!(tracker.conv_to_call.get("new-cid").map(String::as_str), Some("call_new"));

    let full = serde_json::to_string(&json!({
        "type": "SYSTEM_MESSAGE",
        "status": "DONE",
        "created_at": "2026-12-01T10:35:10Z",
        "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T10:35:10Z sender=new-cid priority=MESSAGE_PRIORITY_HIGH content=Finished after partial write\n</SYSTEM_MESSAGE>"
    }))
    .unwrap();
    let split = full.len() / 2;
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&tpath).unwrap();
        f.write_all(full.as_bytes().get(..split).unwrap()).unwrap();
        f.flush().unwrap();
    }
    assert!(tracker.sync_with_homes(sid, &homes, true, t0 + 10_000).is_empty());
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&tpath).unwrap();
        f.write_all(full.as_bytes().get(split..).unwrap()).unwrap();
        f.write_all(b"\n").unwrap();
        f.flush().unwrap();
    }
    let changes = tracker.sync_with_homes(sid, &homes, true, t0 + 11_000);
    assert_eq!(changes.len(), 1, "{changes:?}");
    assert_eq!(changes[0].call_id, "call_new");
    assert_eq!(changes[0].state, "completed");
    assert_eq!(changes[0].last_message.as_deref(), Some("Finished after partial write"));
}

/// Invalid session ids and symlinks are refused.
#[test]
fn rejects_path_traversal_and_symlinks() {
    assert!(!valid_session_id(""));
    assert!(!valid_session_id("../escape"));
    assert!(!valid_session_id("a/b"));
    assert!(!valid_session_id("a\\b"));
    assert!(!valid_session_id("id\0bad"));
    assert!(valid_session_id("f8f17055-7e1f-4fbb-9e69-fec918b0497f"));

    #[cfg(unix)]
    {
        let tmp = tempfile::tempdir().unwrap();
        let outside = tmp.path().join("outside.jsonl");
        std::fs::write(&outside, "{}\n").unwrap();
        let logs = tmp.path().join("antigravity-cli/brain/safe-id/.system_generated/logs");
        std::fs::create_dir_all(&logs).unwrap();
        std::os::unix::fs::symlink(&outside, logs.join("transcript.jsonl")).unwrap();
        assert!(open_transcript(&[tmp.path().to_path_buf()], "safe-id").is_none());
    }
}

/// Log rebuilds (`work_below::names_subagents` and `kind_index::names_subagent`) include
/// Antigravity's `invoke_subagent` tool calls when scanning a disk-backed event log.
#[tokio::test]
async fn log_index_and_work_below_recognize_invoke_subagent() {
    let tmp = tempfile::tempdir().unwrap();
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"argv": ["python3", fake]}},
        "defaultHarness": "antigravity",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, tmp.path()).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub
        .new_session(NewRequest {
            harness: Some("antigravity".into()),
            cwd: Some(std::env::temp_dir()),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    session.meta.lock().unwrap().agent_session_id = Some("acp-root".to_owned());
    hub.append(
        &session,
        "in",
        "tool_call",
        json!({
            "jsonrpc": "2.0",
            "method": crate::rpc::method::SESSION_UPDATE,
            "params": {
                "sessionId": "acp-root",
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_agy_1",
                    "name": "invoke_subagent",
                    "status": "in_progress",
                    "rawInput": {"Role": "Workspace Explorer", "TypeName": "research", "Prompt": "Explore"}
                }
            }
        }),
    );

    let tree = hub.subagents_from_log(&session, "inc");
    assert_eq!(
        tree.running_now(true),
        vec![("call_agy_1", Some("Workspace Explorer"))],
        "disk-backed log rebuild must include invoke_subagent"
    );
    hub.shutdown_all().await;
}

fn now_iso_utc() -> String {
    let secs = crate::store::now_ms() / 1000;
    let z = (secs / 86_400) as i64 + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let rem = secs % 86_400;
    format!("{year:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", rem / 3600, (rem % 3600) / 60, rem % 60)
}
