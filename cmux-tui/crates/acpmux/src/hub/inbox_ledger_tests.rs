//! The resend ledger (`inbox_ledger.rs`): a resend reads only the records past the last one
//! read, and answers as a read of the whole log does.

use super::*;

/// A hub with one idle chat `id`, its store in memory and no agent.
fn hub_with_chat(id: &str) -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve(id).unwrap();
    (hub, session)
}

fn noticed(hub: &Hub, session: &Session, notice: &str, ids: &[&str]) {
    hub.append(
        session,
        "mux",
        "inbox_noticed",
        json!({"noticePromptId": notice, "promptIds": ids}),
    );
}

fn answered(hub: &Hub, session: &Session, notice: &str, ids: &[&str], text: &str) {
    let msg = json!({"noticePromptId": notice, "promptIds": ids,
        "answer": {"stopReason": "end_turn", "text": text}});
    hub.append(session, "mux", "inbox_answered", msg);
}

fn same(a: &Facts, b: &Facts) -> bool {
    let answer = |f: &Facts| f.answer.as_ref().map(|a| a.as_ref().ok().cloned());
    (a.found, a.removed, a.noticed, &a.surge_thread)
        == (b.found, b.removed, b.noticed, &b.surge_thread)
        && answer(a) == answer(b)
}

#[tokio::test]
async fn a_second_resend_reads_past_the_first_and_sees_the_answer_that_came_after() {
    let (hub, session) = hub_with_chat("ledger-chat");
    hub.append(&session, "mux", "inbox", json!({"promptId": "a", "text": "hi"}));
    let first = hub.inbox_facts(&session, "a");
    assert!(first.found && !first.noticed && first.answer.is_none());
    let read = hub.inbox_ledgers.through(&session.id).unwrap();
    assert_eq!(read, hub.settled_seq(&session));
    // Its notice went in and was answered after that resend.
    noticed(&hub, &session, "notice-1", &["a"]);
    answered(&hub, &session, "notice-1", &["a"], "done");
    let second = hub.inbox_facts(&session, "a");
    assert!(second.noticed);
    let answer = second.answer.clone().unwrap().unwrap();
    assert_eq!(answer["text"], "done");
    assert!(hub.inbox_ledgers.through(&session.id).unwrap() > read, "the ledger read on");
    let reply = hub.logged_inbox_answer(&session, "a").unwrap().unwrap();
    assert_eq!(reply.pointer("/_meta/acpmux/duplicate").unwrap(), true);
    assert_eq!(reply["text"], "done");
}

#[tokio::test]
async fn the_ledger_answers_every_message_as_a_whole_read_does() {
    let (hub, session) = hub_with_chat("ledger-many");
    let ids: Vec<String> = (0..12).map(|i| format!("m{i}")).collect();
    for (round, id) in ids.iter().enumerate() {
        hub.append(&session, "mux", "inbox", json!({"promptId": id, "text": "x"}));
        // Every message asked about as the log grows, as a sender's resends do.
        for asked in &ids[..=round] {
            let ledger = hub.inbox_facts(&session, asked);
            let whole = hub.inbox_facts_whole(&session, asked);
            assert!(same(&ledger, &whole), "{asked} at round {round}");
        }
        let carried: Vec<&str> = ids[..=round].iter().map(String::as_str).collect();
        let notice = format!("notice-{round}");
        noticed(&hub, &session, &notice, &carried);
        if round % 3 == 0 {
            answered(&hub, &session, &notice, &carried, &notice);
        }
        if round % 4 == 1 {
            hub.append(&session, "mux", "inbox_removed", json!({"promptId": id}));
        }
    }
    for id in &ids {
        assert!(same(&hub.inbox_facts(&session, id), &hub.inbox_facts_whole(&session, id)), "{id}");
    }
}

#[tokio::test]
async fn a_full_ledger_lets_the_oldest_message_go_and_reads_it_whole_again() {
    let (hub, session) = hub_with_chat("ledger-full");
    for i in 0..=LEDGER_PROMPTS {
        let id = format!("p{i}");
        hub.append(&session, "mux", "inbox", json!({"promptId": id}));
        assert!(hub.inbox_facts(&session, &id).found);
    }
    answered(&hub, &session, "late", &["p0"], "late");
    let again = hub.inbox_facts(&session, "p0");
    assert!(again.found);
    assert_eq!(again.answer.unwrap().unwrap()["text"], "late");
}

/// This thread's CPU time.
fn thread_cpu() -> std::time::Duration {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `t` is a valid timespec for the call to fill.
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut t) };
    std::time::Duration::new(t.tv_sec as u64, t.tv_nsec as u32)
}

/// Duress: a long live chat on disk (`ACPMUX_LEDGER_RECORDS` records, 40,000 by default, one
/// in ten an inbox record) resent to as a coordinator does, every message asked again as the
/// log grows. Prints the CPU of the resends read whole (as before) and through the ledger.
/// `cargo test -p acpmux --lib ledger_duress -- --ignored --nocapture`
#[tokio::test]
#[ignore = "duress measure"]
async fn ledger_duress() {
    let root = std::env::temp_dir().join(format!("acpmux-ledger-{}", uuid::Uuid::now_v7()));
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "long", "name": "long",
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve("long").unwrap();
    let records: usize =
        std::env::var("ACPMUX_LEDGER_RECORDS").ok().and_then(|v| v.parse().ok()).unwrap_or(40_000);
    let text = "x".repeat(400);
    let mut ids = Vec::new();
    let (mut whole, mut ledger, mut asks) =
        (std::time::Duration::ZERO, std::time::Duration::ZERO, 0u32);
    for i in 0..records {
        if i % 10 == 0 {
            let id = format!("m{i}");
            hub.append(&session, "mux", "inbox", json!({"promptId": id, "text": text}));
            ids.push(id);
        } else {
            hub.append(&session, "agent", "session/update", json!({"i": i, "text": text}));
        }
        // A resend of the last 8 messages every 500 records, past the first half of the log.
        if i % 500 == 499 && i > records / 2 {
            hub.store.flush().unwrap();
            for id in ids.iter().rev().take(8) {
                let at = thread_cpu();
                let a = hub.inbox_facts_whole(&session, id);
                whole += thread_cpu() - at;
                let at = thread_cpu();
                let b = hub.inbox_facts(&session, id);
                ledger += thread_cpu() - at;
                assert!(same(&a, &b), "{id}");
                asks += 1;
            }
        }
    }
    println!(
        "ledger_duress: {records} records, {asks} resends: whole {:?} ({:?}/resend), ledger {:?} ({:?}/resend)",
        whole,
        whole / asks.max(1),
        ledger,
        ledger / asks.max(1)
    );
    let _ = std::fs::remove_dir_all(&root);
}
