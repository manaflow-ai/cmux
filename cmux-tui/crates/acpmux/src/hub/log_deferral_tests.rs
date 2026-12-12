//! A Codex chat's log keeps one snapshot per stretch of a command's output (`store/deferred.rs`).

use super::*;
use crate::store::EventRecord;
use std::collections::BTreeMap;

fn session(hub: &Hub, id: &str) -> Arc<Session> {
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "codex chat", "harness": "codex",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    hub.make_session(meta)
}

fn hub() -> Arc<Hub> {
    let mut config = Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    Hub::new(config, store)
}

fn update(update: Value) -> Value {
    json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": update}})
}

/// A Codex chat as codex-acp sends it: per turn a prompt, a command whose updates each carry its
/// increment and, every few, its whole output so far, its end (with the output on even turns,
/// without on odd ones) and an answer. The last command is still running.
fn codex_chat(turns: usize, steps: usize) -> Vec<(&'static str, String, Value)> {
    let mut out = Vec::new();
    for turn in 0..turns {
        let id = format!("call_{turn}");
        out.push(("mux", "user_message".to_owned(), json!({"text": format!("prompt {turn}")})));
        out.push(("in", "tool_call".to_owned(), update(json!({"sessionUpdate": "tool_call", "toolCallId": id, "title": "cargo test", "kind": "execute", "status": "in_progress"}))));
        let mut output = String::new();
        for step in 0..steps {
            let piece = format!("{step:06} {}\n", "o".repeat(80));
            output.push_str(&piece);
            let mut u = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "_meta": {"terminal_output_delta": {"data": piece}}});
            if step % 4 == 0 {
                u["content"] =
                    json!([{"type": "content", "content": {"type": "text", "text": output}}]);
            }
            out.push(("in", "tool_call_update".to_owned(), update(u)));
        }
        if turn + 1 == turns {
            break;
        }
        let mut end = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed", "rawOutput": {"exit_code": 0}});
        if turn % 2 == 0 {
            end["content"] =
                json!([{"type": "content", "content": {"type": "text", "text": output}}]);
        }
        out.push(("in", "tool_call_update".to_owned(), update(end)));
        out.push(("in", "agent_message_chunk".to_owned(), update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("answer {turn}")}}))));
        out.push((
            "mux",
            "turn_result".to_owned(),
            json!({"status": "completed", "stopReason": "end_turn"}),
        ));
    }
    out
}

fn transcript(records: &[EventRecord]) -> Vec<crate::transcript::Item> {
    let mut t = crate::transcript::Transcript::default();
    for rec in records {
        t.apply_event(&serde_json::to_value(rec).unwrap());
    }
    t.items
}

fn bytes(records: &[EventRecord]) -> usize {
    records.iter().map(|r| serde_json::to_string(r).unwrap().len() + 1).sum()
}

/// Leo, 2026-10-29: "as in i want ours to load fast too". The log a chat restarts and opens from
/// replays to the transcript its live stream showed, at every turn's end and after shutdown, and
/// is under half the bytes.
#[test]
fn a_codex_chats_log_replays_as_its_live_stream_at_half_the_bytes() {
    let hub = hub();
    let s = session(&hub, "c");
    let mut live = hub.events.subscribe();
    let chat = codex_chat(5, 64);
    let mut heard = Vec::new();
    for (dir, kind, msg) in &chat {
        hub.append(&s, dir, kind, msg.clone());
        while let Ok(event) = live.try_recv() {
            heard.push((*event.record).clone());
        }
    }
    // Clients hear every record as sent, in order.
    let sent: Vec<_> = heard
        .iter()
        .filter(|r| r.msg.pointer("/params/update/_meta/acpmux").is_none())
        .map(|r| r.msg.clone())
        .collect();
    let originals: Vec<_> = chat.iter().map(|(_, _, m)| m.clone()).collect();
    assert!(originals.iter().all(|m| sent.contains(m)));
    let logged = hub.store.events("c", 0, usize::MAX).unwrap();
    // At each turn's end the log replays to what the stream showed then.
    for end in logged.iter().filter(|r| r.kind == "turn_result") {
        let upto = |records: &[EventRecord]| -> Vec<EventRecord> {
            records.iter().filter(|r| r.seq <= end.seq).cloned().collect()
        };
        assert_eq!(transcript(&upto(&logged)), transcript(&upto(&heard)), "at seq {}", end.seq);
    }
    // The running command's newest output is stored at shutdown.
    hub.store_deferred(&s);
    let logged = hub.store.events("c", 0, usize::MAX).unwrap();
    assert_eq!(transcript(&logged), transcript(&heard));
    let sent_bytes = bytes(&heard);
    let logged_bytes = bytes(&logged);
    assert!(logged_bytes * 2 < sent_bytes, "{logged_bytes} logged of {sent_bytes} sent");
}

/// A fork's copy of its parent's records (`append_at` with a time) is stored as copied.
#[test]
fn a_copied_record_is_stored_whole() {
    let hub = hub();
    let s = session(&hub, "f");
    let chat = codex_chat(1, 8);
    for (dir, kind, msg) in &chat {
        let _ = hub.append_at(&s, dir, kind, msg.clone(), None, Some(5));
    }
    let logged: Vec<_> =
        hub.store.events("f", 0, usize::MAX).unwrap().into_iter().map(|r| r.msg).collect();
    assert_eq!(logged, chat.into_iter().map(|(_, _, m)| m).collect::<Vec<_>>());
}

/// Leo, 2026-12-09: "flat or no growth in cpu/memory/even disk". A long command's increments
/// stay in its log up to the budget only (`Deferral::trim_delta`): its log grows with its
/// updates, not its output, and replays as its live stream did. A copy is stored as copied.
#[test]
fn a_long_commands_increments_stay_in_its_log_up_to_the_budget() {
    const BUDGET: usize = 64 << 10;
    let delta_bytes = |records: &[EventRecord]| -> usize {
        records
            .iter()
            .filter_map(|r| r.msg.pointer("/params/update/_meta/terminal_output_delta/data"))
            .filter_map(Value::as_str)
            .map(str::len)
            .sum()
    };
    let hub = hub();
    let s = session(&hub, "d");
    let mut live = hub.events.subscribe();
    // Two turns of 4,000 updates, 88 bytes each: 344 KiB of increments per command.
    let chat = codex_chat(2, 4000);
    let mut heard = Vec::new();
    for (dir, kind, msg) in &chat {
        hub.append(&s, dir, kind, msg.clone());
        while let Ok(event) = live.try_recv() {
            heard.push((*event.record).clone());
        }
    }
    hub.store_deferred(&s);
    let logged = hub.store.events("d", 0, usize::MAX).unwrap();
    // Clients heard every increment; the log keeps the budget's worth per command.
    assert!(delta_bytes(&heard) >= 2 * 4000 * 88, "{} heard", delta_bytes(&heard));
    assert!(delta_bytes(&logged) <= 2 * BUDGET, "{} logged", delta_bytes(&logged));
    let noted = logged
        .iter()
        .filter(|r| r.msg.pointer("/params/update/_meta/acpmux/droppedOutputDelta").is_some())
        .count();
    // The bare ones past a call's budget are heard live, not logged.
    assert!(noted >= 2 * 512, "{noted} updates noted");
    assert_eq!(transcript(&logged), transcript(&heard));
    // A fork's copy keeps every increment.
    let f = session(&hub, "e");
    for (dir, kind, msg) in &chat {
        let _ = hub.append_at(&f, dir, kind, msg.clone(), None, Some(5));
    }
    let copied = hub.store.events("e", 0, usize::MAX).unwrap();
    assert_eq!(delta_bytes(&copied), delta_bytes(&heard));
}

/// An export (a move to another host) mid-command carries the command's newest output.
#[test]
fn an_export_mid_command_carries_the_newest_output() {
    let hub = hub();
    let s = session(&hub, "x");
    let chat = codex_chat(1, 8);
    for (dir, kind, msg) in &chat {
        hub.append(&s, dir, kind, msg.clone());
    }
    let newest = chat
        .iter()
        .rev()
        .find_map(|(_, _, m)| m.pointer("/params/update/content"))
        .unwrap()
        .clone();
    let dest =
        std::env::temp_dir().join(format!("acpmux-deferral-export-{}", uuid::Uuid::now_v7()));
    let bundle = hub.export(&s, &dest).unwrap();
    let text = std::fs::read_to_string(bundle.join("events").join("000001.ndjson")).unwrap();
    let _ = std::fs::remove_dir_all(&dest);
    let last = text
        .lines()
        .rev()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find_map(|r| r.pointer("/msg/params/update/content").cloned());
    assert_eq!(last, Some(newest));
}

/// A memory store whose appends of `refused` kinds (all, when empty) fail while `refusing` is set.
struct RefusingStore {
    inner: Box<dyn Store>,
    refusing: Arc<AtomicBool>,
    refused: &'static [&'static str],
}

impl Store for RefusingStore {
    fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        let refuse = self.refusing.load(Ordering::SeqCst)
            && (self.refused.is_empty() || self.refused.contains(&record.kind.as_str()));
        anyhow::ensure!(!refuse, "disk full");
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
}

/// A held snapshot the store refuses when it is due is stored first at the next record; the
/// record that made it due is stored as it would be, refused only by the store itself.
#[test]
fn output_the_store_refused_is_stored_at_the_next_record() {
    let cases: [&'static [&'static str]; 2] = [&[], &["tool_call_update"]];
    for refused in cases {
        let mut config = Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let inner = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
        let refusing = Arc::new(AtomicBool::new(false));
        let store = RefusingStore { inner, refusing: refusing.clone(), refused };
        let hub = Hub::new(config, Box::new(store));
        let s = session(&hub, "r");
        let chat = codex_chat(1, 8);
        for (dir, kind, msg) in &chat {
            hub.append(&s, dir, kind, msg.clone());
        }
        refusing.store(true, Ordering::SeqCst);
        let (_, logged) = hub.append_logged(&s, "mux", "status", json!({"status": "idle"}), None);
        assert_eq!(logged, !refused.is_empty(), "stored unless the store refuses it too");
        refusing.store(false, Ordering::SeqCst);
        hub.append(&s, "mux", "status", json!({"status": "running"}));
        let logged = hub.store.events("r", 0, usize::MAX).unwrap();
        let newest =
            chat.iter().rev().find_map(|(_, _, m)| m.pointer("/params/update/content")).unwrap();
        let last_output =
            logged.iter().rev().find_map(|r| r.msg.pointer("/params/update/content")).unwrap();
        assert_eq!(last_output, newest, "{refused:?}");
        assert_eq!(logged.last().unwrap().msg["status"], "running");
        let sent: Vec<EventRecord> = chat
            .iter()
            .enumerate()
            .map(|(i, (d, k, m))| EventRecord {
                seq: i as u64 + 1,
                at: 0,
                dir: (*d).into(),
                kind: k.clone(),
                msg: m.clone(),
                host_seq: None,
            })
            .collect();
        assert_eq!(transcript(&logged), transcript(&sent), "{refused:?}");
    }
}

/// A newer record that the store also refuses leaves the waiting one to be stored before it.
#[test]
fn a_refused_newer_record_drops_nothing_waiting() {
    let mut config = Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let inner = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let refusing = Arc::new(AtomicBool::new(false));
    let store = RefusingStore { inner, refusing: refusing.clone(), refused: &[] };
    let hub = Hub::new(config, Box::new(store));
    let s = session(&hub, "n");
    let chat = codex_chat(1, 8);
    for (dir, kind, msg) in &chat {
        hub.append(&s, dir, kind, msg.clone());
    }
    refusing.store(true, Ordering::SeqCst);
    hub.append(&s, "mux", "status", json!({"status": "idle"}));
    let mut end = chat.last().unwrap().2.clone();
    end["params"]["update"]["status"] = json!("completed");
    end["params"]["update"]["content"] =
        json!([{"type": "content", "content": {"type": "text", "text": "the end"}}]);
    assert!(!hub.append_logged(&s, "in", "tool_call_update", end, None).1);
    refusing.store(false, Ordering::SeqCst);
    hub.append(&s, "mux", "status", json!({"status": "running"}));
    let logged = hub.store.events("n", 0, usize::MAX).unwrap();
    let newest =
        chat.iter().rev().find_map(|(_, _, m)| m.pointer("/params/update/content")).unwrap();
    let last_output =
        logged.iter().rev().find_map(|r| r.msg.pointer("/params/update/content")).unwrap();
    assert_eq!(last_output, newest, "the waiting output survives the refused end");
}

/// What a [`KillableStore`] does: how many writes it took, from which one on it refuses every write
/// (a killed daemon writes nothing more), and whether it refuses held bodies' writes or removals.
#[derive(Clone)]
struct Kill {
    writes: Arc<std::sync::atomic::AtomicUsize>,
    at: Arc<std::sync::atomic::AtomicUsize>,
    refuse_held: Arc<AtomicBool>,
    refuse_removals: Arc<AtomicBool>,
}

impl Kill {
    fn never() -> Self {
        Self {
            writes: Arc::default(),
            at: Arc::new(std::sync::atomic::AtomicUsize::new(usize::MAX)),
            refuse_held: Arc::default(),
            refuse_removals: Arc::default(),
        }
    }

    /// From now on, the `at`-th write and every one after it fail.
    fn at(&self, at: usize) {
        self.writes.store(0, Ordering::SeqCst);
        self.at.store(at, Ordering::SeqCst);
    }

    fn write(&self) -> anyhow::Result<()> {
        let n = self.writes.fetch_add(1, Ordering::SeqCst);
        anyhow::ensure!(n < self.at.load(Ordering::SeqCst), "test: the daemon was killed");
        Ok(())
    }
}

/// A store a daemon's kill leaves as it was: `inner` outlives the hub, and a hub opened on it
/// again reads what it held. Every write goes through [`Kill`].
struct KillableStore {
    inner: Arc<dyn Store>,
    kill: Kill,
}

impl Store for KillableStore {
    fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
        self.kill.write()?;
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        self.kill.write()?;
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> anyhow::Result<()> {
        self.kill.write()?;
        let refused =
            if held.is_some() { &self.kill.refuse_held } else { &self.kill.refuse_removals };
        anyhow::ensure!(!refused.load(Ordering::SeqCst), "test: the disk refused it");
        self.inner.keep_held(id, slot, held)
    }
    fn kept_held(&self, id: &str) -> anyhow::Result<Vec<(String, Vec<u8>)>> {
        self.inner.kept_held(id)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.kill.write()?;
        self.inner.delete(id)
    }
}

fn hub_on(inner: &Arc<dyn Store>, kill: &Kill) -> Arc<Hub> {
    let mut config = Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    Hub::new(config, Box::new(KillableStore { inner: inner.clone(), kill: kill.clone() }))
}

/// The next daemon on what `inner` held: chat `id` read from the store as a restart reads it, and
/// caught up (its log's tail counted, what the last run left beside it stored).
fn restarted(inner: &Arc<dyn Store>, id: &str) -> Arc<Hub> {
    let hub = hub_on(inner, &Kill::never());
    let meta = inner.load(id).unwrap().expect("the chat is gone");
    hub.install_stored_session(meta, false, false, true);
    let session = hub.sessions.lock().unwrap().get(id).cloned().unwrap();
    hub.catch_up(&session);
    hub
}

fn turn_diff(turn: &str, text: &str) -> Value {
    json!({"jsonrpc": "2.0", "method": "codex.turn/diff/updated", "params": {"method": "turn/diff/updated", "params": {"turnId": turn, "diff": text}}})
}

/// Each call's (by id) or turn's newest output folded in seq order, and the newest of all those
/// the records carry, as ranks: every text in these tests is `<call or turn>:<rank>`.
fn ranks(records: &[EventRecord]) -> BTreeMap<String, (u32, u32)> {
    let mut sorted: Vec<&EventRecord> = records.iter().collect();
    sorted.sort_by_key(|r| r.seq);
    let mut out = BTreeMap::new();
    for record in sorted {
        let Some((name, rank)) = output(record).and_then(|text| text.split_once(':')) else {
            continue;
        };
        let Ok(rank) = rank.parse::<u32>() else { continue };
        let entry = out.entry(name.to_owned()).or_insert((rank, rank));
        *entry = (rank, entry.1.max(rank));
    }
    out
}

/// The output a record carries: a call's content text, or a turn's diff.
fn output(record: &EventRecord) -> Option<&str> {
    let msg = &record.msg;
    msg.pointer("/params/update/content/0/content/text")
        .or_else(|| msg.pointer("/params/params/diff"))
        .and_then(Value::as_str)
}

fn snapshot(id: &str, text: &str, status: Option<&str>) -> Value {
    let mut u = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "_meta": {"terminal_output_delta": {"data": "x\n"}}, "content": [{"type": "content", "content": {"type": "text", "text": text}}]});
    if let Some(status) = status {
        u["status"] = json!(status);
    }
    update(u)
}

fn started(id: &str) -> Value {
    update(
        json!({"sessionUpdate": "tool_call", "toolCallId": id, "title": "cargo test", "kind": "execute", "status": "in_progress"}),
    )
}

/// A Codex chat that holds every kind of body: a command with growing snapshots ended by an
/// update with no content, a second whose end carries its output, a turn diff or two, the
/// answer and the turn's end; then a prompt, a diff of the next turn and a command still running.
fn held_chat() -> Vec<(&'static str, &'static str, Value)> {
    let ended = |id: &str| {
        update(
            json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed"}),
        )
    };
    let diff = "codex.turn/diff/updated";
    vec![
        ("mux", "user_message", json!({"text": "prompt 0"})),
        ("in", "tool_call", started("a")),
        ("in", "tool_call_update", snapshot("a", "a:1", None)),
        ("in", "tool_call_update", snapshot("a", "a:2", None)),
        ("in", "tool_call_update", snapshot("a", "a:3", None)),
        ("in", "tool_call_update", ended("a")),
        ("in", "tool_call", started("b")),
        ("in", "tool_call_update", snapshot("b", "b:1", None)),
        ("in", "tool_call_update", snapshot("b", "b:2", None)),
        ("in", "tool_call_update", snapshot("b", "b:9", Some("completed"))),
        ("in", diff, turn_diff("t1", "t1:1")),
        ("in", diff, turn_diff("t1", "t1:2")),
        (
            "in",
            "agent_message_chunk",
            update(
                json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "done"}}),
            ),
        ),
        ("mux", "turn_result", json!({"status": "completed", "stopReason": "end_turn"})),
        ("mux", "user_message", json!({"text": "prompt 1"})),
        ("in", diff, turn_diff("t2", "t2:1")),
        ("in", "tool_call", started("c")),
        ("in", "tool_call_update", snapshot("c", "c:1", None)),
        ("in", "tool_call_update", snapshot("c", "c:2", None)),
    ]
}

/// `held_chat` through a hub on `inner` whose store `kill` kills at its `at`-th write from the
/// chat's creation on; the hub is then dropped with no shutdown. What clients heard (every record
/// the store took, as sent).
fn run_until_killed(inner: &Arc<dyn Store>, kill: &Kill, at: usize) -> Vec<EventRecord> {
    run_some_until_killed(inner, kill, at, usize::MAX)
}

/// [`run_until_killed`] over the first `records` of `held_chat` only.
fn run_some_until_killed(
    inner: &Arc<dyn Store>,
    kill: &Kill,
    at: usize,
    records: usize,
) -> Vec<EventRecord> {
    let hub = hub_on(inner, kill);
    let s = session(&hub, "k");
    let mut live = hub.events.subscribe();
    kill.at(at);
    let mut heard = Vec::new();
    for (dir, kind, msg) in held_chat().into_iter().take(records) {
        hub.append(&s, dir, kind, msg);
        while let Ok(event) = live.try_recv() {
            heard.push((*event.record).clone());
        }
    }
    heard
}

/// Leo's design (agent-service-v2, "Stop is exit"): "A deferred tool-output body is written when
/// its stub is". A daemon killed with snapshots and a diff held stores them at its next start, and
/// leaves no file behind.
#[test]
fn a_killed_daemon_keeps_the_newest_tool_output() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let _enter = runtime.enter();
    let inner: Arc<dyn Store> = Arc::new(crate::store::MemoryStore::default());
    let heard = run_until_killed(&inner, &Kill::never(), usize::MAX);
    let before = inner.events("k", 0, usize::MAX).unwrap();
    let shown = ranks(&heard);
    assert_eq!(shown.get("c"), Some(&(2, 2)), "the running command's newest was shown");
    assert_eq!(shown.get("t2"), Some(&(1, 1)));
    let logged = ranks(&before);
    assert!(!logged.contains_key("c") && !logged.contains_key("t2"), "held: stubs only");
    assert_eq!(inner.kept_held("k").unwrap().len(), 2, "c's and t2's bodies beside the log");
    let hub = restarted(&inner, "k");
    let after = hub.store.events("k", 0, usize::MAX).unwrap();
    assert_eq!(ranks(&after), shown, "the log folds to what the stream showed");
    assert_eq!(transcript(&after), transcript(&heard));
    assert!(inner.kept_held("k").unwrap().is_empty(), "every file removed once stored");
    // And again: a second start stores nothing twice.
    let again = restarted(&inner, "k");
    assert_eq!(again.store.events("k", 0, usize::MAX).unwrap().len(), after.len());
}

/// A kill at each write the chat makes (an append, a held body's write or removal, a save): the
/// log the next start reads folds every call and turn to at least the newest output a record
/// stored before the kill showed, never lands an older output after a newer one, stores no output
/// twice and leaves no file.
#[test]
fn a_kill_at_any_write_keeps_what_the_log_showed() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let _enter = runtime.enter();
    let writes = {
        let inner: Arc<dyn Store> = Arc::new(crate::store::MemoryStore::default());
        let kill = Kill::never();
        run_until_killed(&inner, &kill, usize::MAX);
        kill.writes.load(Ordering::SeqCst)
    };
    assert!(writes > held_chat().len(), "{writes} writes");
    for at in 0..=writes {
        let inner: Arc<dyn Store> = Arc::new(crate::store::MemoryStore::default());
        let heard = run_until_killed(&inner, &Kill::never(), at);
        let hub = restarted(&inner, "k");
        let logged = hub.store.events("k", 0, usize::MAX).unwrap();
        let kept = ranks(&logged);
        for (name, (_, newest)) in ranks(&heard) {
            let (last, _) = kept.get(&name).copied().unwrap_or((0, 0));
            assert!(
                last >= newest,
                "kill at write {at}: {name} folds to {last}, {newest} was shown"
            );
        }
        for (name, (last, newest)) in &kept {
            assert_eq!(
                last, newest,
                "kill at write {at}: an older {name} landed after a newer one"
            );
        }
        let mut outputs: Vec<&str> = logged.iter().filter_map(output).collect();
        let all = outputs.len();
        outputs.sort_unstable();
        outputs.dedup();
        assert_eq!(outputs.len(), all, "kill at write {at}: an output stored twice: {logged:#?}");
        assert!(inner.kept_held("k").unwrap().is_empty(), "kill at write {at}: a file stays");
    }
}

/// A body stored late whose file's removal failed: the next start reads the file past, since the
/// log holds the body, and stores nothing twice. Killed just after a command's end with no content
/// (its newest snapshot stored late before it), and just after a turn's end (its diff).
#[test]
fn a_held_file_the_log_already_holds_is_read_past() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let _enter = runtime.enter();
    let through = |kind: &str| {
        held_chat().iter().position(|(_, k, _)| *k == kind).map_or(usize::MAX, |at| at + 1)
    };
    let command_end = held_chat()
        .iter()
        .position(|(_, _, m)| m.pointer("/params/update/status").is_some_and(|s| s == "completed"))
        .map_or(usize::MAX, |at| at + 1);
    for (records, name) in [(command_end, "a:"), (through("turn_result"), "t1:")] {
        let inner: Arc<dyn Store> = Arc::new(crate::store::MemoryStore::default());
        let kill = Kill::never();
        kill.refuse_removals.store(true, Ordering::SeqCst);
        run_some_until_killed(&inner, &kill, usize::MAX, records);
        let before = inner.events("k", 0, usize::MAX).unwrap();
        let count = |records: &[EventRecord]| {
            records.iter().filter(|r| output(r).is_some_and(|t| t.starts_with(name))).count()
        };
        assert_eq!(count(&before), 1, "{name} its newest, stored late");
        let left = inner.kept_held("k").unwrap();
        assert_eq!(left.len(), 1, "{name} its file stayed");
        let body = String::from_utf8_lossy(&left[0].1).into_owned();
        assert!(body.contains(name), "{name} the file is not its body: {body}");
        let hub = restarted(&inner, "k");
        let after = hub.store.events("k", 0, usize::MAX).unwrap();
        let outputs = |records: &[EventRecord]| records.iter().filter_map(output).count();
        assert_eq!(outputs(&after), outputs(&before), "{name} an output stored again");
        assert!(inner.kept_held("k").unwrap().is_empty(), "{name} a file stays");
    }
}

/// A held body that cannot be written beside the log is not held: its record is stored whole.
#[test]
fn a_snapshot_whose_file_fails_is_stored_whole() {
    let inner: Arc<dyn Store> = Arc::new(crate::store::MemoryStore::default());
    let kill = Kill::never();
    kill.refuse_held.store(true, Ordering::SeqCst);
    let heard = run_until_killed(&inner, &kill, usize::MAX);
    let logged = inner.events("k", 0, usize::MAX).unwrap();
    let stubs = logged
        .iter()
        .filter(|r| {
            r.msg.pointer("/params/update/_meta/acpmux/supersededContent").is_some()
                || r.msg.pointer("/params/acpmuxSupersededDiff").is_some()
        })
        .count();
    assert_eq!(stubs, 0, "{logged:#?}");
    assert_eq!(ranks(&logged), ranks(&heard));
    assert!(inner.kept_held("k").unwrap().is_empty());
}

/// A command that prints without end costs its log a fixed number of records: its bare updates
/// past the budget are heard live and left out of the log, and the chat folds the same.
#[test]
fn a_command_that_prints_without_end_logs_a_bounded_number_of_updates() {
    let hub = hub();
    let s = session(&hub, "n");
    let mut live = hub.events.subscribe();
    let chat = codex_chat(1, 6000);
    let mut heard = Vec::new();
    for (dir, kind, msg) in &chat {
        hub.append(&s, dir, kind, msg.clone());
        while let Ok(event) = live.try_recv() {
            heard.push((*event.record).clone());
        }
    }
    hub.store_deferred(&s);
    let logged = hub.store.events("n", 0, usize::MAX).unwrap();
    let updates =
        |records: &[EventRecord]| records.iter().filter(|r| r.kind == "tool_call_update").count();
    assert_eq!(updates(&heard), 6000);
    // 64 KiB of increments at 88 bytes, 512 bare ones, and the snapshots every fourth update.
    assert!(updates(&logged) < 6000 / 4 + 1000, "{} logged", updates(&logged));
    assert_eq!(transcript(&logged), transcript(&heard));
    let seqs: Vec<u64> = logged.iter().map(|r| r.seq).collect();
    assert!(seqs.windows(2).all(|w| w[0] < w[1]));
}
