use super::*;
use std::io::Write;

const PARENT_CID: &str = "f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d";
const CHILD_CID: &str = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
const CALL_ID: &str = "call_agy_tail_1";

fn agy_hub(home: &std::path::Path) -> Result<Arc<Hub>, Box<dyn std::error::Error>> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"kind": "acp", "argv": ["agy", "acp"]}},
        "defaultHarness": "antigravity",
        "store": {"mode": "memory"}
    }))?;
    let store = crate::store::open(&cfg.store, home)?;
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "chat-agy",
        "name": "chat-agy",
        "harness": "antigravity",
        "family": "antigravity",
        "cwd": home,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "agentSessionId": PARENT_CID
    }))?;
    store.save(&meta)?;
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = home.to_path_buf();
    hub.set_harness_homes(homes);
    Ok(hub)
}

#[tokio::test]
async fn poll_emits_live_progress_and_completion_from_child_transcript()
-> Result<(), Box<dyn std::error::Error>> {
    let home =
        std::env::temp_dir().join(format!("acpmux-agy-subagent-tailer-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy")?;

    // Seed an Antigravity `invoke_subagent` completion with `conversationId`.
    {
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_own(Some(PARENT_CID));
        let mut params = json!({
            "sessionId": "chat-agy",
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": CALL_ID,
                "name": "invoke_subagent",
                "status": "completed",
                "rawInput": {"Role": "Transcript Scout", "TypeName": "research", "Prompt": "Inspect logs"},
                "content": [{
                    "type": "content",
                    "content": {
                        "type": "text",
                        "text": format!("Created the following subagent:\n{{\"conversationId\": \"{CHILD_CID}\"}}")
                    }
                }]
            }
        });
        tree.annotate_live(&mut params, true);
    }

    // Write live running steps to the child transcript.
    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 0,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:21Z",
                "content": "Inspect logs"
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:22Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 500,
                "cache_read_tokens": 0,
                "output_tokens": 120,
                "tool_calls": [
                    {"name": "read_file", "args": {"Path": "\"/repo/src/subagents.rs\""}}
                ]
            })
        )?;
        f.flush()?;
    }

    let mut tails = HashMap::new();
    let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
    assert!(keep, "child is still running");

    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    let progress = events
        .iter()
        .find(|e| e.kind == "subagent_progress")
        .ok_or("expected subagent_progress record")?;
    let sub = progress
        .msg
        .pointer("/params/_meta/acpmux/subagents/0")
        .ok_or("expected annotated subagent progress")?;
    assert_eq!(sub["id"], CALL_ID);
    assert_eq!(sub["agentId"], CHILD_CID);
    assert_eq!(sub["state"], "running");
    assert_eq!(sub["tokens"], 620);
    assert_eq!(sub["toolUses"], 1);
    assert_eq!(sub["action"], "Read subagents.rs");
    assert_eq!(sub["model"], "gemini-4-neon-high");

    // Append completion (`send_message` to parent + final `PLANNER_RESPONSE`).
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 2,
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:23Z",
                "content": "ok"
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:24Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 300,
                "cache_read_tokens": 400,
                "output_tokens": 50,
                "tool_calls": [
                    {"name": "send_message", "args": {"Recipient": format!("\"{PARENT_CID}\""), "Message": "\"Found 2 gaps.\""}}
                ]
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 4,
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:25Z",
                "content": format!("Message sent to \"{PARENT_CID}\".")
            })
        )?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 5,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-16T07:28:26Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 50,
                "cache_read_tokens": 500,
                "output_tokens": 10,
                "content": "Reported."
            })
        )?;
        f.flush()?;
    }

    let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
    assert!(!keep, "tailer stops once no Antigravity subagents remain running");

    let mut events = Vec::new();
    hub.store.scan("chat-agy", 0, &mut |e| {
        events.push(e);
        true
    })?;
    let ended = events
        .iter()
        .find(|e| e.kind == "subagent_state_update")
        .ok_or("expected subagent_state_update record")?;
    let sub = ended
        .msg
        .pointer("/params/_meta/acpmux/subagents/0")
        .ok_or("expected annotated subagent completion")?;
    assert_eq!(sub["id"], CALL_ID);
    assert_eq!(sub["state"], "completed");
    assert_eq!(sub["agentId"], CHILD_CID);
    assert_eq!(sub["result"], "Found 2 gaps.");
    assert_eq!(sub["lastMessage"], "Found 2 gaps.");
    assert_eq!(sub["tokens"], 1930);

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}
