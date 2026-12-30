//! Cold archive of old chats through the hub (`hub/cold_archive.rs`).

use super::*;
use crate::config::{Config, StoreMode};

struct Root(PathBuf);

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: 1_000 + seq, dir: dir.into(), kind: kind.into(), msg, host_seq: None }
}

/// A chat with `turns` prompts and answers, saved `updated_at` and closed.
fn chat(
    store: &dyn crate::store::Store,
    id: &str,
    updated_at: u64,
    turns: u64,
) -> Vec<EventRecord> {
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": format!("chat {id}"),
        "harness": "claude", "cwd": "/tmp", "status": "closed", "createdAt": 1,
        "updatedAt": updated_at, "lastSeq": turns * 2, "eventCount": turns * 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let mut records = Vec::new();
    for turn in 0..turns {
        records.push(record(
            turn * 2 + 1,
            "mux",
            "user_message",
            json!({"text": format!("question {turn} {}", "q".repeat(400))}),
        ));
        records.push(record(
            turn * 2 + 2,
            "in",
            "agent_message_chunk",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": {"sessionUpdate": "agent_message_chunk", "messageId": format!("m{turn}"), "content": {"type": "text", "text": format!("answer {turn}")}}}}),
        ));
    }
    for r in &records {
        store.append(id, r).unwrap();
    }
    store.close_log(id);
    records
}

fn open(root: &Path) -> (Config, Arc<Hub>) {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, root).unwrap());
    (cfg, hub)
}

#[tokio::test]
async fn archive_lists_from_its_preview_and_opens_back() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let records = {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        let records = chat(&*store, "old", 2, 5);
        store.flush().unwrap();
        records
    };
    let (_, hub) = open(&root.0);
    let session = hub.resolve("old").unwrap();
    let mut heard = hub.subscribe();
    let summary = hub.cold_archive_request(session.clone(), true).await.unwrap();
    // The watchers hear the row's change, with nothing logged for it.
    let ev = heard.try_recv().unwrap();
    assert_eq!((ev.session_id.as_str(), ev.record.dir.as_str()), ("old", COLD_CHANGED));
    let cold = &summary["coldArchive"];
    assert_eq!(cold["messages"], json!(10), "{summary}");
    let last = cold["last"].as_array().unwrap();
    assert_eq!(last.len(), PREVIEW_MESSAGES);
    assert_eq!(last[2], json!({"role": "assistant", "text": "answer 4", "at": 1_010}));
    assert!(last[1]["text"].as_str().unwrap().ends_with('…'), "{}", last[1]);
    assert!(hub.store.is_cold("old"));
    // Archiving it again changes nothing.
    assert!(hub.cold_archive_request(session.clone(), true).await.is_err());
    hub.store.flush().unwrap();
    hub.shutdown_all().await;
    drop(hub);

    // A new daemon lists it and reads every log at its start, without opening the archive: one
    // that would not decode stays as it is.
    let archive = root.0.join("sessions").join("old").join(crate::store::COLD_FILE);
    let kept = std::fs::read(&archive).unwrap();
    std::fs::write(&archive, b"not zstd").unwrap();
    let (_, hub) = open(&root.0);
    hub.load_logs();
    let session = hub.resolve("old").unwrap();
    assert_eq!(hub.session_list_summary(&session)["coldArchive"]["messages"], json!(10));
    assert_eq!(std::fs::read(&archive).unwrap(), b"not zstd");
    std::fs::write(&archive, &kept).unwrap();

    // Opening it brings the log back, byte for byte, and the preview goes.
    hub.session_log_on_screen(&session).await;
    assert!(!hub.store.is_cold("old"));
    assert!(session.meta().cold.is_none());
    assert!(hub.session_summary(&session).get("coldArchive").is_none());
    assert_eq!(hub.events("old", 0, 100).unwrap(), records);
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_replay_rehydrates_and_unarchive_is_explicit_too() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let records = {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        let mut records = chat(&*store, "a", 2, 3);
        records.extend(chat(&*store, "b", 2, 2));
        store.flush().unwrap();
        records
    };
    let (_, hub) = open(&root.0);
    for id in ["a", "b"] {
        hub.cold_archive_request(hub.resolve(id).unwrap(), true).await.unwrap();
    }
    let mut replayed = Vec::new();
    hub.scan_events("a", 0, &mut |r| {
        replayed.push(r);
        true
    })
    .unwrap();
    assert_eq!(replayed, records[..6]);
    assert!(hub.resolve("a").unwrap().meta().cold.is_none());

    let b = hub.resolve("b").unwrap();
    hub.cold_archive_request(b.clone(), false).await.unwrap();
    assert!(!hub.store.is_cold("b"));
    assert!(b.meta().cold.is_none());
    assert_eq!(hub.events("b", 0, 100).unwrap(), records[6..]);
    hub.shutdown_all().await;
}

#[tokio::test]
async fn the_automatic_pass_takes_only_chats_idle_past_the_setting() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let day = 86_400_000;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", now_ms() - 40 * day, 2);
        chat(&*store, "recent", now_ms() - 10 * day, 2);
        chat(&*store, "today", now_ms(), 2);
        store.flush().unwrap();
    }
    // An idle chat's log was last written when it last changed (`log_back_lately`, #79543).
    age_log(&root.0, "old", now_ms() - 40 * day);
    age_log(&root.0, "recent", now_ms() - 10 * day);
    let (_, hub) = open(&root.0);
    let after = std::time::Duration::from_millis(30 * day);
    assert_eq!(hub.cold_pass_after(after), 1);
    assert!(hub.store.is_cold("old"));
    assert!(!hub.store.is_cold("recent"));
    assert!(!hub.store.is_cold("today"));
    // A chat with an agent attached or a turn open is left too: here, one a client attached.
    let recent = hub.resolve("recent").unwrap();
    recent.attached.fetch_add(1, Ordering::SeqCst);
    assert_eq!(hub.cold_pass_after(std::time::Duration::from_millis(day)), 0);
    recent.attached.fetch_sub(1, Ordering::SeqCst);
    assert_eq!(hub.cold_pass_after(std::time::Duration::from_millis(day)), 1);
    assert!(hub.store.is_cold("recent"));
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_chat_brought_back_is_not_archived_again_by_the_pass_until_the_hold_ends() {
    // A lane VM, 2026-11-26/27: the 30-day pass took back the chats a read had just
    // brought back (a read leaves `updated_at`), 2,249 rehydrates of 453 chats in 5.5 h.
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let day = 86_400_000;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", now_ms() - 40 * day, 2);
        store.flush().unwrap();
    }
    // An idle chat's log was last written when it last changed (`log_back_lately`, #79543).
    age_log(&root.0, "old", now_ms() - 40 * day);
    let (_, hub) = open(&root.0);
    let after = std::time::Duration::from_millis(30 * day);
    assert_eq!(hub.cold_pass_after(after), 1);
    assert!(hub.store.is_cold("old"));
    let gauge = || crate::gauges::global().status()["coldRehydrates"].clone();
    let (rehydrates, held) =
        (gauge()["rehydrates"].as_u64().unwrap(), gauge()["heldBack"].as_u64().unwrap());
    // A read brings it back; the pass leaves it for the hold.
    let session = hub.resolve("old").unwrap();
    assert_eq!(hub.history(&session, 10).len(), 2);
    assert!(!hub.store.is_cold("old"));
    hub.settle_rehydrated();
    assert!(gauge()["rehydrates"].as_u64().unwrap() > rehydrates, "{}", gauge());
    assert_eq!(hub.cold_pass_after(after), 0);
    assert!(!hub.store.is_cold("old"));
    assert!(gauge()["heldBack"].as_u64().unwrap() > held, "{}", gauge());
    // The hold over, the pass takes it as before.
    let past = now_ms() - REARCHIVE_HOLD_MS - 1;
    hub.cold_recent.lock().unwrap().at.insert("old".into(), past);
    // The disk's copy of the hold (`log_back_lately`): the log came back now, so still held.
    assert_eq!(hub.cold_pass_after(after), 0);
    age_log(&root.0, "old", past);
    assert_eq!(hub.cold_pass_after(after), 1);
    assert!(hub.store.is_cold("old"));
    hub.shutdown_all().await;
}

/// Sets the write time of every file of chat `id`'s log under `root` to `at` (ms).
fn age_log(root: &Path, id: &str, at: u64) {
    fn walk(dir: &Path, id: &str, at: std::time::SystemTime, in_log: bool) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            let ty = entry.file_type().unwrap();
            if ty.is_dir() {
                let parent_is_chat = dir.file_name().is_some_and(|n| n == id);
                walk(&path, id, at, in_log || (parent_is_chat && name == "events"));
            } else if ty.is_file() && in_log {
                let file = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
                file.set_modified(at).unwrap();
            }
        }
    }
    let at = std::time::UNIX_EPOCH + std::time::Duration::from_millis(at);
    walk(root, id, at, false);
}

#[tokio::test]
async fn a_chat_brought_back_stays_out_of_the_pass_after_a_restart() {
    // A developer Mac, 2026-12-08..10: `Recent` lived in memory, so each of 45 daemon starts
    // archived again the chats reads had brought back (about 17k archives, 70% of them in the
    // 10 minutes after a start). The log's write time keeps the hold across a restart.
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let day = 86_400_000;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", now_ms() - 40 * day, 2);
        store.flush().unwrap();
    }
    // An idle chat's log was last written when it last changed (`log_back_lately`, #79543).
    age_log(&root.0, "old", now_ms() - 40 * day);
    let after = std::time::Duration::from_millis(30 * day);
    {
        let (_, hub) = open(&root.0);
        assert_eq!(hub.cold_pass_after(after), 1);
        let session = hub.resolve("old").unwrap();
        assert_eq!(hub.history(&session, 10).len(), 2);
        assert!(!hub.store.is_cold("old"));
        hub.settle_rehydrated();
        hub.shutdown_all().await;
    }
    // A new daemon: nothing in its `Recent`, the log came back minutes ago.
    let (_, hub) = open(&root.0);
    assert!(hub.cold_recent.lock().unwrap().len() == 0);
    assert_eq!(hub.cold_pass_after(after), 0);
    assert!(!hub.store.is_cold("old"));
    // Past the hold, the pass takes it as before.
    age_log(&root.0, "old", now_ms() - REARCHIVE_HOLD_MS - 1);
    assert_eq!(hub.cold_pass_after(after), 1);
    assert!(hub.store.is_cold("old"));
    hub.shutdown_all().await;
}

#[test]
fn log_back_lately_holds_a_log_written_since_its_last_change() {
    let now = 10 * REARCHIVE_HOLD_MS;
    // Rehydrated (or compacted) a minute ago, unchanged for days: held.
    assert!(log_back_lately(Some(now - 60_000), now - 3 * REARCHIVE_HOLD_MS, now));
    // Written past the hold: not held.
    assert!(!log_back_lately(Some(now - REARCHIVE_HOLD_MS), 0, now));
    // A record moved `updated_at` with the write: a change, not a read; the cutoff decides.
    assert!(!log_back_lately(Some(now - 60_000), now - 60_000, now));
    // A cold chat has no log to read a time from.
    assert!(!log_back_lately(None, 0, now));
}

#[test]
fn the_recent_set_stays_under_its_cap_and_lets_go_past_the_hold() {
    let mut recent = Recent::default();
    let t = 1_000_000u64;
    let mut evicted = 0;
    for i in 0..RECENT_CAP + 10 {
        evicted += recent.note(&format!("c{i}"), t);
    }
    assert_eq!(recent.len(), RECENT_CAP);
    assert_eq!(evicted, 10, "the oldest ten go, counted");
    assert!(!recent.lately("c0", t) && recent.lately(&format!("c{}", RECENT_CAP + 9), t));
    // One chat brought back over and over keeps one entry and a bounded queue.
    for n in 0..3 * RECENT_CAP as u64 {
        recent.note("again", t + n);
    }
    assert!(recent.order.len() <= 2 * RECENT_CAP + 1, "{}", recent.order.len());
    assert!(recent.len() <= RECENT_CAP);
    // Past the hold, the next note lets everything older go, not counted as evicted.
    let later = t + 3 * RECENT_CAP as u64 + REARCHIVE_HOLD_MS;
    assert_eq!(recent.note("late", later), 0);
    assert_eq!(recent.len(), 1);
    assert!(!recent.lately("again", later) && recent.lately("late", later));
}

#[test]
fn the_setting_is_off_by_default() {
    assert_eq!(auto_after(&json!({})), None);
    assert_eq!(auto_after(&json!({"agents": {"chats": {"coldArchiveAfterDays": 3}}})), None);
    assert_eq!(
        auto_after(&json!({"agents": {"chats": {"coldArchive": true}}})),
        Some(std::time::Duration::from_secs(30 * 86_400))
    );
    assert_eq!(
        auto_after(
            &json!({"agents.chats.coldArchive": true, "agents.chats.coldArchiveAfterDays": 7})
        ),
        Some(std::time::Duration::from_secs(7 * 86_400))
    );
}

#[tokio::test]
async fn a_rehydrate_on_any_path_drops_the_preview() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", 2, 3);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    let session = hub.resolve("old").unwrap();
    hub.cold_archive_request(session.clone(), true).await.unwrap();
    assert!(session.meta().cold.is_some());
    // A read straight through the store, not the hub's open: the turn summary's.
    assert_eq!(hub.history(&session, 10).len(), 3);
    assert!(!hub.store.is_cold("old"));
    // The hook queued it; the worker (or this call) drops the preview.
    hub.settle_rehydrated();
    assert!(session.meta().cold.is_none());
    assert!(hub.session_summary(&session).get("coldArchive").is_none());
    hub.shutdown_all().await;
    drop(hub);
    let (_, hub) = open(&root.0);
    assert!(hub.resolve("old").unwrap().meta().cold.is_none(), "session.json has no preview");
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_preview_left_by_a_crash_goes_at_the_next_start() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let records = {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        let records = chat(&*store, "old", 2, 3);
        store.flush().unwrap();
        records
    };
    let (_, hub) = open(&root.0);
    hub.cold_archive_request(hub.resolve("old").unwrap(), true).await.unwrap();
    hub.shutdown_all().await;
    drop(hub);
    // The log comes back with no hub to drop the preview: a crash right after a rehydrate.
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        assert!(store.rehydrate("old").unwrap());
        assert!(store.load("old").unwrap().unwrap().cold.is_some());
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.load_logs();
    let session = hub.resolve("old").unwrap();
    assert!(session.meta().cold.is_none());
    assert!(hub.session_log_loaded(&session));
    assert_eq!(hub.events("old", 0, 100).unwrap(), records);
    hub.shutdown_all().await;
}

/// Second review of #39141 (F2): the startup pass leaves a cold chat's log unread. Decompressed
/// after the pass, the chat took the pass's end for its own read, so its log was never read: its
/// transfer authority stayed unset, and the ownership checks refused it.
#[tokio::test]
async fn a_chat_decompressed_after_a_restart_reads_its_log() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", 2, 3);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.cold_archive_request(hub.resolve("old").unwrap(), true).await.unwrap();
    hub.store.flush().unwrap();
    hub.shutdown_all().await;
    drop(hub);
    // A daemon's restart: the logs are read after its ready line, the archived one's not.
    let store = crate::store::open(&cfg.store, &root.0).unwrap();
    let hub = Hub::new_deferred(cfg.clone(), store, crate::mailbox::Mailbox::memory());
    hub.load_logs();
    assert!(hub.logs_loaded());
    let session = hub.resolve("old").unwrap();
    assert!(session.meta().cold.is_some() && session.transfer_blocked().is_none());
    hub.cold_archive_request(session.clone(), false).await.unwrap();
    assert!(session.meta().cold.is_none() && !hub.store.is_cold("old"));
    assert!(!hub.session_log_loaded(&session), "decompressed, its log is still to be read");
    // The next request reads it, as `_acpmux/info` does.
    hub.session_log(&session).await;
    assert!(hub.session_log_loaded(&session));
    assert_eq!(session.transfer_blocked(), Some(false), "its transfer authority is restored");
    hub.shutdown_all().await;
}

/// Second review of #39141 (F3): a read that brought the log back between an archive's commit
/// and its preview going in left the worker no preview to drop; the preview then went in, and the
/// hot chat stayed marked archived, refused for another archive.
#[tokio::test]
async fn a_rehydrate_before_the_preview_goes_in_leaves_no_preview() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let records = {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        let records = chat(&*store, "old", 2, 3);
        store.flush().unwrap();
        records
    };
    let (_, hub) = open(&root.0);
    let session = hub.resolve("old").unwrap();
    // Right after the commit: a read straight through the store brings the log back, and the
    // worker drains its hook.
    AFTER_COLD_COMMIT.set(Some(|hub: &Hub, session: &Session| {
        assert!(hub.store.is_cold(&session.id));
        assert_eq!(hub.store.events(&session.id, 0, 100).unwrap().len(), 6);
        assert_eq!(hub.settle_rehydrated(), 0, "no preview yet");
    }));
    let hosted = std::collections::HashSet::new();
    assert_eq!(hub.cold_archive_chat(&session, None, &hosted).unwrap_err(), "changed");
    assert!(!hub.store.is_cold("old"));
    assert!(session.meta().cold.is_none(), "no preview for a hot chat");
    assert!(hub.session_summary(&session).get("coldArchive").is_none());
    assert_eq!(hub.events("old", 0, 100).unwrap(), records);
    // It archives again.
    hub.cold_archive_chat(&session, None, &hosted).unwrap();
    assert!(hub.store.is_cold("old") && session.meta().cold.is_some());
    hub.shutdown_all().await;
}

/// Third review of #39141 (F1): a preview's messages went to a peer unmasked, and a cut through a
/// token left its head, which no masking after the cut knows for one. The cut comes after the
/// mask, and a peer's list row and change notification read each message masked.
#[tokio::test]
async fn a_peer_reads_a_preview_masked_even_where_the_cut_splits_a_secret() {
    use crate::rpc::{Message, method};
    let token = format!("gh{}_{}", "p", "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS1234");
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    // The answer's token starts 9 characters before the preview's cut.
    let long = format!("{} {token} and more", "y".repeat(PREVIEW_CHARS - 10));
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        let meta = json!({
            "schema": crate::store::META_SCHEMA, "id": "old", "name": "chat old",
            "harness": "claude", "cwd": "/tmp", "status": "closed", "createdAt": 1,
            "updatedAt": 2, "lastSeq": 2, "eventCount": 2,
        });
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        let prompt =
            record(1, "mux", "user_message", json!({"text": format!("push with {token}")}));
        let answer = record(
            2,
            "in",
            "agent_message_chunk",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": {"sessionUpdate": "agent_message_chunk", "messageId": "m0", "content": {"type": "text", "text": long}}}}),
        );
        store.append("old", &prompt).unwrap();
        store.append("old", &answer).unwrap();
        store.close_log("old");
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    let session = hub.resolve("old").unwrap();
    let summary = hub.cold_archive_request(session.clone(), true).await.unwrap();
    let last = summary["coldArchive"]["last"].as_array().unwrap().clone();
    assert_eq!(last.len(), 2, "{summary}");
    // Here, the whole prompt keeps its raw text; the cut answer is masked before its cut.
    assert_eq!(last[0]["text"], format!("push with {token}"));
    let cut = last[1]["text"].as_str().unwrap();
    assert!(!cut.contains("ghp_"), "the cut left the token's head: {cut}");
    assert!(cut.ends_with("[GitHub P…"), "{cut}");
    assert_eq!(cut.chars().count(), PREVIEW_CHARS + 1);
    // A peer's list row and change notification.
    let list = Message::ok(json!(1), json!({"sessions": [hub.session_list_summary(&session)]}));
    let changed = Message::notification(
        method::MUX_SESSION_CHANGED,
        json!({"sessionId": "old", "session": summary, "kind": COLD_CHANGED}),
    );
    for msg in [list, changed] {
        let out = crate::server::peer_text::masked(&msg).expect("the row carries a secret");
        let text = match out {
            Message::Response { result: Some(result), .. } => result.to_string(),
            Message::Notification { params: Some(params), .. } => params.to_string(),
            other => panic!("{other:?}"),
        };
        assert!(!text.contains("ghp_"), "a raw token reached a peer: {text}");
        assert!(text.contains("push with [GitHub Personal Access Token]"), "{text}");
    }
    hub.shutdown_all().await;
}

/// Any read of a cold-archived chat brings its log back (a large one: seconds of decode, hash
/// and sync), from whichever task asked: an append, a history page, a scan. On the daemon's
/// multi-thread runtime that work hands the worker's other tasks to another thread first, so a
/// runtime with one worker keeps running them meanwhile (RFD 0124 R2).
#[tokio::test(flavor = "multi_thread", worker_threads = 1)]
async fn a_read_that_brings_a_chat_back_holds_no_runtime_worker() {
    use crate::store::REHYDRATE_PAUSES;
    use std::sync::atomic::{AtomicU64, Ordering};
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-hub-{}", uuid::Uuid::now_v7())));
    let old = format!("old-{}", uuid::Uuid::now_v7());
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, &old, 2, 2);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.cold_archive_request(hub.resolve(&old).unwrap(), true).await.unwrap();
    assert!(hub.store.is_cold(&old), "the chat is archived");

    // A task that counts every 5 ms it gets to run, and a pause that stands in a large
    // archive's decode, counting how often that task ran meanwhile.
    let ticks = Arc::new(AtomicU64::new(0));
    let t = ticks.clone();
    let ticker = tokio::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            t.fetch_add(1, Ordering::SeqCst);
        }
    });
    let ran = Arc::new(std::sync::Mutex::new(Vec::new()));
    let (t, r) = (ticks.clone(), ran.clone());
    let pause = move || {
        let before = t.load(Ordering::SeqCst);
        std::thread::sleep(std::time::Duration::from_millis(500));
        r.lock().unwrap().push(t.load(Ordering::SeqCst) - before);
    };
    REHYDRATE_PAUSES.lock().unwrap().insert(old.clone(), Arc::new(pause));
    // The read runs as a task on the one worker; the test's own body is not a worker.
    let (h, id) = (hub.clone(), old.clone());
    let read = tokio::spawn(async move { h.events(&id, 0, 100).map(|e| e.len()) }).await;
    REHYDRATE_PAUSES.lock().unwrap().remove(&old);
    ticker.abort();
    assert_eq!(read.unwrap().unwrap(), 4, "the read found the chat's records");
    let ran = ran.lock().unwrap().clone();
    assert!(!ran.is_empty(), "the read brought the cold chat back");
    assert!(
        ran.iter().all(|&n| n > 0),
        "the runtime ran no task while a cold chat came back: {ran:?}"
    );
}

/// Automatic cold-archive passes cap both chat count and uncompressed bytes per pass while always
/// making progress on at least one chat, reporting `has_more` only when another eligible chat
/// remains.
#[tokio::test]
async fn cold_pass_respects_chat_and_byte_caps_and_reports_more() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-cap-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let day = 86_400_000;
    let base = now_ms() - 40 * day;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        for i in 0..4u64 {
            chat(&*store, &format!("c{i}"), base + i * 1_000, 4);
        }
        store.flush().unwrap();
    }
    for i in 0..4u64 {
        age_log(&root.0, &format!("c{i}"), base + i * 1_000);
    }
    let (_, hub) = open(&root.0);
    hub.load_logs();
    let after = std::time::Duration::from_millis(30 * day);

    // Chat cap of 2 archives the 2 oldest and reports more eligible.
    assert_eq!(hub.cold_pass_after_capped(after, 2, u64::MAX), (2, true));
    assert!(hub.store.is_cold("c0"));
    assert!(hub.store.is_cold("c1"));
    assert!(!hub.store.is_cold("c2"));
    assert!(!hub.store.is_cold("c3"));

    // Byte cap of 1 byte still archives 1 chat so a chat larger than PASS_MAX_BYTES makes progress.
    assert_eq!(hub.cold_pass_after_capped(after, 16, 1), (1, true));
    assert!(hub.store.is_cold("c2"));
    assert!(!hub.store.is_cold("c3"));

    // Final eligible chat drains the backlog cleanly with has_more == false.
    assert_eq!(hub.cold_pass_after_capped(after, 16, 1), (1, false));
    assert!(hub.store.is_cold("c3"));
    assert_eq!(hub.cold_pass_after_capped(after, 16, u64::MAX), (0, false));
    hub.shutdown_all().await;
}

/// Cold-archiving a chat releases its in-memory log-derived session caches so idle archived chats
/// do not retain history folds or dedupe indices in RAM.
#[tokio::test]
async fn cold_archive_releases_session_log_caches() {
    let root = Root(std::env::temp_dir().join(format!("acpmux-cold-mem-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "old", 2, 5);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.load_logs();
    let session = hub.resolve("old").unwrap();

    // Populate session-level log caches before archiving.
    *session.history_fold.lock().unwrap() = Some(Default::default());
    *session.message_ids.lock().unwrap() =
        Some(std::collections::HashSet::from(["m-1".to_owned()]));
    *session.prompt_index.lock().unwrap() = Some(Default::default());

    hub.cold_archive_request(session.clone(), true).await.unwrap();
    assert!(hub.store.is_cold("old"));
    assert!(session.history_fold.lock().unwrap().is_none(), "history_fold cleared");
    assert!(session.message_ids.lock().unwrap().is_none(), "message_ids cleared");
    assert!(session.prompt_index.lock().unwrap().is_none(), "prompt_index cleared");
    hub.shutdown_all().await;
}

/// Streaming preview extraction via `scan_matching` + `project_records` matches `text_entries`
/// and writes no throwaway `search-index/` directory before `commit_cold`.
#[tokio::test]
async fn cold_archive_preview_streams_without_writing_search_index() {
    let root =
        Root(std::env::temp_dir().join(format!("acpmux-cold-stream-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "stream", 2, 6);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.load_logs();

    let mut streamed = Vec::new();
    crate::session_search::project_records(
        |feed| {
            hub.store.scan_matching("stream", 0, &preview_line_may_match, &mut |rec| {
                feed(rec);
                true
            })
        },
        &mut |entry| streamed.push(entry),
    )
    .unwrap();
    let search_index_dir = root.0.join("sessions").join("stream").join("search-index");
    assert!(
        !search_index_dir.exists(),
        "streaming cold-archive preview must not create search-index/"
    );

    let mut indexed = Vec::new();
    hub.store.text_entries("stream", &mut |entry| indexed.push(entry)).unwrap();
    assert_eq!(streamed, indexed);
    hub.shutdown_all().await;
}

/// Metadata/detail reads, time-breakdown seeding (even with a saved `time-breakdown.json`),
/// `session_log_if_warm`, and `session_auth` sibling scans must never rehydrate a cold-archived
/// chat.
#[tokio::test]
async fn cold_archive_skips_rehydration_for_metadata_time_breakdown_and_auth() {
    let root =
        Root(std::env::temp_dir().join(format!("acpmux-cold-norehyd-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        chat(&*store, "cold-chat", 2, 4);
        store.flush().unwrap();
    }
    let (_, hub) = open(&root.0);
    hub.load_logs();
    let session = hub.resolve("cold-chat").unwrap();
    // Save a real `time-breakdown.json` beside the session before archiving so the cold seed
    // path would have read the copy and called `fold_past` if unguarded.
    hub.seed_time_breakdown(&session, true);
    let tb_file = root.0.join("sessions").join("cold-chat").join(crate::hub::time_breakdown::FILE);
    assert!(tb_file.is_file(), "precondition: time-breakdown.json saved before cold archive");

    hub.cold_archive_request(session.clone(), true).await.unwrap();
    hub.store.flush().unwrap();
    hub.shutdown_all().await;
    drop(hub);

    // Restart with deferred log loading (as the daemon runs in production).
    let store = crate::store::open(&cfg.store, &root.0).unwrap();
    let hub = Hub::new_deferred(cfg.clone(), store, crate::mailbox::Mailbox::memory());
    hub.load_logs();
    let session = hub.resolve("cold-chat").unwrap();
    assert!(session.meta().cold.is_some() && hub.store.is_cold("cold-chat"));

    // 1. `session_log_if_warm` must skip cold-archived chats without unpacking `cold.zst`.
    hub.session_log_if_warm(&session).await;
    assert!(
        hub.store.is_cold("cold-chat") && session.meta().cold.is_some(),
        "session_log_if_warm must not rehydrate a cold-archived chat"
    );

    // 2. `session_detail` and `seed_time_breakdown` must skip cold-archived chats even when
    //    `time-breakdown.json` exists on disk.
    let detail = hub.session_detail(&session);
    assert!(detail.get("coldArchive").is_some_and(|v| !v.is_null()));
    hub.seed_time_breakdown(&session, false);
    hub.seed_time_breakdown(&session, true);
    assert!(
        hub.store.is_cold("cold-chat") && session.meta().cold.is_some(),
        "session_detail / seed_time_breakdown must not rehydrate a cold-archived chat"
    );

    // 3. `session_auth` (including `sibling_turn` over chats in the same cwd/harness) must not
    //    rehydrate cold-archived chats.
    let cwd = session.read_meta(|m| m.cwd.clone());
    let harness = session.read_meta(|m| m.harness.clone());
    let _ = hub.session_auth(Some(&session), None, false).await;
    let target = crate::protocol::auth::SessionAuthTarget {
        harness,
        cwd: Some(cwd),
        host: None,
        route_id: None,
    };
    let _ = hub.session_auth(None, Some(&target), false).await;
    assert!(
        hub.store.is_cold("cold-chat") && session.meta().cold.is_some(),
        "session_auth must not rehydrate cold-archived chats"
    );

    // 4. After explicit unarchive (`cold_archive_request(..., false)`), `session_log_if_warm`
    //    loads the log and restores transfer authority as before.
    hub.cold_archive_request(session.clone(), false).await.unwrap();
    assert!(!hub.store.is_cold("cold-chat") && session.meta().cold.is_none());
    hub.session_log_if_warm(&session).await;
    assert!(hub.session_log_loaded(&session));
    assert_eq!(session.transfer_blocked(), Some(false));
    hub.shutdown_all().await;
}
