//! Regression tests for cached child transcript file handles, atomic-rename replacement,
//! missing-transcript exponential backoff, deferred telemetry flush, and `VerifiedRoot` reuse.

use super::*;
use std::io::Write;
#[cfg(unix)]
use std::os::fd::AsRawFd;

const PARENT_CID: &str = "f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d";
const CHILD_CID: &str = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
const CHILD_CID_2: &str = "8e94800f-57b4-4b41-b178-f15c4a62c3ae";
const CALL_ID: &str = "call_agy_cache_1";

fn agy_hub(home: &std::path::Path) -> Result<Arc<Hub>, Box<dyn std::error::Error>> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"kind": "acp", "argv": ["agy", "acp"]}},
        "defaultHarness": "antigravity",
        "store": {"mode": "memory"}
    }))?;
    let store = crate::store::open(&cfg.store, home)?;
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "chat-agy-cache",
        "name": "chat-agy-cache",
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

fn seed_child(session: &Session, call_id: &str, child_cid: &str) {
    let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
    tree.set_own(Some(PARENT_CID));
    let mut params = json!({
        "sessionId": session.id,
        "update": {
            "sessionUpdate": "tool_call_update",
            "toolCallId": call_id,
            "name": "invoke_subagent",
            "status": "completed",
            "rawInput": {"Role": "Cache Tester", "TypeName": "research", "Prompt": "Test"},
            "rawOutput": {"conversationId": child_cid}
        }
    });
    tree.annotate_live(&mut params, true);
}

#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn cached_file_handle_reads_appends_truncation_and_releases_on_completion()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-fd-cache-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy-cache")?;
    seed_child(&session, CALL_ID, CHILD_CID);

    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:01Z",
                "input_tokens": 100,
                "output_tokens": 20,
                "tool_calls": [{"name": "read_file", "args": {"Path": "\"a.rs\""}}]
            })
        )?;
        f.flush()?;
    }

    let mut tails = HashMap::new();
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let fd1 = tails
        .get(CALL_ID)
        .and_then(|e| e.open_file.as_ref())
        .map(AsRawFd::as_raw_fd)
        .ok_or("expected cached open_file after initial poll")?;

    // Unchanged steady-state poll keeps the exact same FD open.
    tokio::time::advance(Duration::from_secs(1)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let fd2 = tails
        .get(CALL_ID)
        .and_then(|e| e.open_file.as_ref())
        .map(AsRawFd::as_raw_fd)
        .ok_or("expected cached open_file after unchanged poll")?;
    assert_eq!(fd1, fd2, "unchanged tick must reuse cached File descriptor");

    // Append a new step: cached FD reads it without reopening.
    tokio::time::advance(Duration::from_secs(4)).await;
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:05Z",
                "input_tokens": 250,
                "output_tokens": 40,
                "tool_calls": [{"name": "read_file", "args": {"Path": "\"b.rs\""}}]
            })
        )?;
        f.flush()?;
    }
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    let entry = tails.get(CALL_ID).ok_or("missing tail entry")?;
    assert_eq!(entry.open_file.as_ref().map(AsRawFd::as_raw_fd), Some(fd1));
    assert_eq!(entry.tail.snapshot().tool_uses, 2);

    // Truncate in place with a terminal completion: cached FD detects len < offset, resets,
    // settles the child, and drops the open descriptor.
    tokio::time::advance(Duration::from_secs(1)).await;
    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:06Z",
                "content": "Finished cleanly."
            })
        )?;
        f.flush()?;
    }
    assert!(!hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert!(
        tails.get(CALL_ID).and_then(|e| e.open_file.as_ref()).is_none(),
        "completed child must release its cached transcript descriptor"
    );

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn cached_file_handle_reopens_after_atomic_rename_replacement()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-fd-rename-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy-cache")?;
    seed_child(&session, CALL_ID, CHILD_CID);

    {
        let mut f = std::fs::File::create(&transcript)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:01Z",
                "input_tokens": 50,
                "tool_calls": [{"name": "read_file", "args": {"Path": "\"a.rs\""}}]
            })
        )?;
        f.flush()?;
    }

    let mut tails = HashMap::new();
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert!(tails.get(CALL_ID).and_then(|e| e.open_file.as_ref()).is_some());

    // Atomically replace transcript.jsonl (unlinking the old inode so nlink drops to 0).
    let tmp = logs.join("transcript.jsonl.tmp");
    {
        let mut f = std::fs::File::create(&tmp)?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:02Z",
                "content": "Replaced via rename."
            })
        )?;
        f.flush()?;
    }
    std::fs::rename(&tmp, &transcript)?;

    assert!(!hub.poll_antigravity_subagents(&session, &mut tails).await);
    let mut ended = false;
    hub.store.scan("chat-agy-cache", 0, &mut |e| {
        if e.kind == "subagent_state_update"
            && e.msg.pointer("/params/update/state") == Some(&json!("completed"))
        {
            ended = true;
        }
        true
    })?;
    assert!(ended, "atomic rename replacement must trigger reopen and settle child");

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn missing_transcript_applies_bounded_exponential_backoff_and_recovers()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-backoff-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home)?;

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy-cache")?;
    seed_child(&session, CALL_ID, CHILD_CID);

    let mut tails = HashMap::new();
    // Miss 1 -> backoff 1s.
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(tails[CALL_ID].miss_streak, 1);

    // Polling before 1s elapses skips the filesystem probe (miss_streak unchanged).
    tokio::time::advance(Duration::from_millis(500)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(tails[CALL_ID].miss_streak, 1);

    // After 1s total -> miss 2 (backoff 2s); after +2s -> miss 3 (backoff 4s).
    tokio::time::advance(Duration::from_millis(500)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(tails[CALL_ID].miss_streak, 2);

    tokio::time::advance(Duration::from_secs(2)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(tails[CALL_ID].miss_streak, 3);
    assert_eq!(missing_backoff(1), Duration::from_secs(1));
    assert_eq!(missing_backoff(3), Duration::from_secs(4));
    assert_eq!(missing_backoff(10), MISSING_BACKOFF_MAX);

    // Create the transcript and advance past the 4s backoff: recovers immediately and resets streak.
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    {
        let mut f = std::fs::File::create(logs.join("transcript.jsonl"))?;
        writeln!(
            f,
            "{}",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-20T01:00:10Z",
                "input_tokens": 120,
                "tool_calls": [{"name": "read_file", "args": {"Path": "\"x.rs\""}}]
            })
        )?;
        f.flush()?;
    }
    tokio::time::advance(Duration::from_secs(4)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(tails[CALL_ID].miss_streak, 0);
    assert!(tails[CALL_ID].next_open_at.is_none());
    assert_eq!(tails[CALL_ID].tail.snapshot().tokens, 120);

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn throttled_telemetry_flushes_after_window_without_new_bytes()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-flush-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    let logs = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    std::fs::create_dir_all(&logs)?;
    let transcript = logs.join("transcript.jsonl");

    let hub = agy_hub(&home)?;
    let session = hub.resolve("chat-agy-cache")?;
    seed_child(&session, CALL_ID, CHILD_CID);

    let append_line = |v: Value| -> std::io::Result<()> {
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&transcript)?;
        writeln!(f, "{v}")?;
        f.flush()
    };
    let count_progress = |hub: &Hub| -> usize {
        let mut n = 0;
        hub.store
            .scan("chat-agy-cache", 0, &mut |e| {
                if e.kind == "subagent_progress" {
                    n += 1;
                }
                true
            })
            .unwrap();
        n
    };

    let mut tails = HashMap::new();
    append_line(json!({
        "step_index": 1,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-20T01:00:01Z",
        "input_tokens": 100,
        "tool_calls": [{"name": "read_file", "args": {"Path": "\"a.rs\""}}]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(count_progress(&hub), 1);

    // +1s inside 3s throttle window: telemetry change is deferred.
    tokio::time::advance(Duration::from_secs(1)).await;
    append_line(json!({
        "step_index": 2,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-20T01:00:02Z",
        "input_tokens": 200,
        "tool_calls": [{"name": "read_file", "args": {"Path": "\"b.rs\""}}]
    }))?;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(count_progress(&hub), 1, "telemetry change within 3s must stay throttled");

    // +2s later with NO new bytes written: cached fast path must still flush deferred telemetry.
    tokio::time::advance(Duration::from_secs(2)).await;
    assert!(hub.poll_antigravity_subagents(&session, &mut tails).await);
    assert_eq!(count_progress(&hub), 2, "deferred telemetry must flush once throttle elapses");

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}

#[cfg(unix)]
#[test]
fn verified_root_reuses_root_and_rejects_symlinks_and_hardlinks()
-> Result<(), Box<dyn std::error::Error>> {
    let home = std::env::temp_dir().join(format!("acpmux-agy-vroot-{}", uuid::Uuid::now_v7()));
    let _ = std::fs::remove_dir_all(&home);
    let logs1 = home.join("brain").join(CHILD_CID).join(".system_generated/logs");
    let logs2 = home.join("brain").join(CHILD_CID_2).join(".system_generated/logs");
    std::fs::create_dir_all(&logs1)?;
    std::fs::create_dir_all(&logs2)?;
    std::fs::write(logs1.join("transcript.jsonl"), "{}\n")?;
    std::fs::write(logs2.join("transcript.jsonl"), "{}\n")?;

    let root = super::super::media_read::VerifiedRoot::open(&home)?;
    let parts = |cid: &str| -> [OsString; 5] {
        [
            "brain".into(),
            cid.into(),
            ".system_generated".into(),
            "logs".into(),
            "transcript.jsonl".into(),
        ]
    };
    assert!(root.open_regular(&parts(CHILD_CID)).is_ok());
    assert!(root.open_regular(&parts(CHILD_CID_2)).is_ok());

    // Symlink must still be rejected.
    let linked_logs = home.join("brain/linked-child/.system_generated/logs");
    std::fs::create_dir_all(&linked_logs)?;
    std::os::unix::fs::symlink(
        logs1.join("transcript.jsonl"),
        linked_logs.join("transcript.jsonl"),
    )?;
    assert!(root.open_regular(&parts("linked-child")).is_err());

    // Hard link (nlink == 2) must still be rejected.
    std::fs::hard_link(logs2.join("transcript.jsonl"), logs2.join("hardlink.jsonl"))?;
    assert!(root.open_regular(&parts(CHILD_CID_2)).is_err());

    let _ = std::fs::remove_dir_all(&home);
    Ok(())
}
