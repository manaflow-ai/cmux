//! Pages of a chat whose tool calls re-send their whole output (`store/superseded.rs`).

use super::*;
use crate::store::{EventRecord, LocalStore, PARSED_BYTES, PARSED_LINES, SessionMeta, Store};
use std::io::Write;

/// The app's open page (webviews `direct.ts`: `limit` 400, `OPEN_PAGE_BYTES` 128 KiB).
const OPEN_LIMIT: usize = 400;
const OPEN_BYTES: usize = 128 * 1024;

fn hub(store: Box<dyn Store>) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg, store)
}

fn meta(id: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "codex chat", "harness": "codex",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn agent(seq: u64, kind: &str, update: Value) -> EventRecord {
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": update}});
    EventRecord { seq, at: seq, dir: "in".into(), kind: kind.into(), msg, host_seq: None }
}

/// A Codex chat as codex-acp logs it: per turn a prompt, a command whose `steps` updates each
/// carry its whole output so far (and the increment, `terminal_output_delta`), its end, and an
/// answer. The last turn's command is still running when `running`.
fn codex_chat(turns: usize, steps: usize, step_bytes: usize, running: bool) -> Vec<EventRecord> {
    let mut out = Vec::new();
    let mut seq = 0;
    let mut next = || {
        seq += 1;
        seq
    };
    for turn in 0..turns {
        let id = format!("call_{turn}");
        let prompt = json!({"text": format!("prompt {turn}")});
        out.push(EventRecord {
            seq: next(),
            at: 0,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: prompt,
            host_seq: None,
        });
        out.push(agent(next(), "tool_call", json!({"sessionUpdate": "tool_call", "toolCallId": id, "title": "cargo test", "kind": "execute", "status": "in_progress"})));
        let mut output = String::new();
        for step in 0..steps {
            let piece = format!("{step:06} {}\n", "o".repeat(step_bytes.saturating_sub(8)));
            output.push_str(&piece);
            let mut update = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "_meta": {"terminal_output_delta": {"data": piece}}});
            if step % 8 == 0 {
                update["content"] =
                    json!([{"type": "content", "content": {"type": "text", "text": output}}]);
            }
            out.push(agent(next(), "tool_call_update", update));
        }
        if running && turn + 1 == turns {
            break;
        }
        out.push(agent(next(), "tool_call_update", json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed", "rawOutput": {"exit_code": 0}, "content": [{"type": "content", "content": {"type": "text", "text": output}}]})));
        out.push(agent(next(), "agent_message_chunk", json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("answer {turn}")}})));
    }
    out
}

/// What a reader that folds a page in order shows of each call (`mergeToolItem`): content
/// replaces, input and `_meta` keys merge (Codex's increments aside), every other field the record
/// names is set, the start is the first record's time and the end the first ending one's.
fn fold(
    records: &[EventRecord],
) -> std::collections::BTreeMap<String, serde_json::Map<String, Value>> {
    let mut calls = std::collections::BTreeMap::<String, serde_json::Map<String, Value>>::new();
    for rec in records {
        let Some(update) = rec.msg.pointer("/params/update").and_then(Value::as_object) else {
            continue;
        };
        let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { continue };
        let call = calls.entry(id.to_owned()).or_default();
        call.entry("startedAt").or_insert(json!(rec.at));
        if matches!(update.get("status").and_then(Value::as_str), Some("completed" | "failed")) {
            call.entry("endedAt").or_insert(json!(rec.at));
        }
        for (key, value) in update {
            match (key.as_str(), value.as_object()) {
                ("rawInput" | "_meta", Some(parts)) => {
                    for (k, v) in parts
                        .iter()
                        .filter(|(k, _)| *k != "terminal_output_delta" && *k != "acpmux")
                    {
                        call.entry(key.clone()).or_insert_with(|| json!({}))[k] = v.clone();
                    }
                }
                _ => {
                    call.insert(key.clone(), value.clone());
                }
            }
        }
    }
    calls
}

fn prompts(page: &EventPage) -> usize {
    page.events.iter().filter(|r| r.kind == "user_message").count()
}

fn transcript(omit: bool) -> EventFilter {
    EventFilter::parse(Some(&json!(["transcript"]))).unwrap().omitting_superseded(omit)
}

/// Leo, 2026-10-29: "as in i want ours to load fast too". A Codex chat's open page held a few
/// snapshots of its last command; it now holds every turn, each call ending as logged.
#[test]
fn a_codex_chats_open_page_holds_its_turns_not_snapshots_of_one_command() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let log = codex_chat(6, 160, 96, true);
    for rec in &log {
        hub.store.append("c", rec).unwrap();
    }
    let open = |omit| {
        hub.events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(omit))
            .unwrap()
    };
    // As the page was: the bound goes to the running command's snapshots.
    let old = open(false);
    assert!(prompts(&old) < 2, "{} prompts in the page", prompts(&old));
    let page = open(true);
    assert_eq!(prompts(&page), 6, "every turn's prompt is in the open page");
    assert!(!page.has_more, "nothing older that the page needs");
    let page_calls = fold(&page.events);
    let log_calls = fold(&log);
    assert_eq!(page_calls, log_calls, "every call ends as logged, the running one too");
    // Each finished call: its start and end. The running one: its start and newest snapshot, and
    // the increments after it.
    let updates = page.events.iter().filter(|r| r.kind == "tool_call_update").count();
    assert!(updates < 5 + 8, "{updates} updates in the page");
    // Older pages and a page by count alone read every record; so does a forward read.
    let all = hub.events_page("c", 0, None, 100_000, None, true, &transcript(false)).unwrap();
    assert_eq!(all.events.len(), log.len());
    let forward =
        hub.events_page("c", 0, None, 100_000, Some(OPEN_BYTES), false, &transcript(true)).unwrap();
    assert!(forward.events.iter().zip(&log).all(|(a, b)| a == b));
    // A page that starts inside the running command (after its start) shows it from the same
    // time, with the same output.
    let start = log.iter().rev().find(|r| r.kind == "tool_call").unwrap().seq;
    let inside = hub
        .events_page("c", start, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
        .unwrap();
    let after: Vec<EventRecord> = log.iter().filter(|r| r.seq > start).cloned().collect();
    assert_eq!(fold(&inside.events), fold(&after));
    assert!(inside.events.len() < 4, "{} records", inside.events.len());
}

/// A page of some kinds only still reads the prompts between them: a call id a later prompt reuses
/// (cx-jzhka) never takes an earlier prompt's output out of the page.
#[test]
fn a_page_of_tool_updates_only_keeps_each_prompts_call_apart() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let prompt = |seq| EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": "again"}),
        host_seq: None,
    };
    let call = |seq, text: &str, status: &str| {
        agent(
            seq,
            "tool_call_update",
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "0", "status": status, "content": [{"type": "text", "text": text}]}),
        )
    };
    let log = vec![
        prompt(1),
        call(2, "first prompt's output", "in_progress"),
        prompt(3),
        call(4, "second prompt's output", "completed"),
    ];
    for rec in &log {
        hub.store.append("c", rec).unwrap();
    }
    let updates =
        EventFilter::parse(Some(&json!(["tool_call_update"]))).unwrap().omitting_superseded(true);
    let page = hub.events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &updates).unwrap();
    assert_eq!(
        page.events,
        vec![log[1].clone(), log[3].clone()],
        "both prompts' calls keep their output"
    );
}

/// The open page's measurements (the PR's Performance table): run with
/// `cargo test -p acpmux --release -- --ignored --nocapture open_page_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn open_page_perf() {
    let root = std::env::temp_dir().join(format!("acpmux-open-page-perf-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
    writer.save(&meta("c")).unwrap();
    // 20 commands x 400 updates, each re-sending its output so far (34 KB at the end).
    for rec in codex_chat(20, 400, 85, false) {
        writer.append("c", &rec).unwrap();
    }
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    // The open, then older pages as the app's `loadOlder` reads them, until 10 prompts show.
    let measure = |label: &str, omit: bool| {
        let mut runs = Vec::new();
        let mut summary = String::new();
        for _ in 0..5 {
            let started = std::time::Instant::now();
            let open = hub
                .events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(omit))
                .unwrap();
            let open_ms = started.elapsed().as_secs_f64() * 1000.0;
            let size = |page: &EventPage| -> usize {
                page.events.iter().map(|r| serde_json::to_vec(r).unwrap().len()).sum()
            };
            let (open_records, open_prompts, open_bytes) =
                (open.events.len(), prompts(&open), size(&open));
            let (mut shown, mut bytes, mut pages) = (open_prompts, open_bytes, 1usize);
            let mut oldest = open.events.first().map(|r| r.seq);
            let mut more = open.has_more;
            while shown < 10 && more {
                let Some(before) = oldest else { break };
                let page = hub
                    .events_page(
                        "c",
                        0,
                        Some(before),
                        OPEN_LIMIT,
                        Some(256 * 1024),
                        true,
                        &transcript(omit),
                    )
                    .unwrap();
                pages += 1;
                shown += prompts(&page);
                bytes += size(&page);
                oldest = page.events.first().map(|r| r.seq);
                more = page.has_more;
            }
            let total_ms = started.elapsed().as_secs_f64() * 1000.0;
            runs.push((open_ms, total_ms));
            summary = format!(
                "open page {open_records} records, {open_prompts} prompts, {open_bytes} bytes; {pages} pages and {bytes} bytes to show {shown} prompts"
            );
        }
        let median = |pick: fn(&(f64, f64)) -> f64| {
            let mut times: Vec<f64> = runs.iter().map(pick).collect();
            times.sort_by(f64::total_cmp);
            times[times.len() / 2]
        };
        let (open, total) = (median(|r| r.0), median(|r| r.1));
        println!("{label}: {summary}; median open {open:.1} ms, to 10 prompts {total:.1} ms");
    };
    measure("before", false);
    measure("after", true);
    let _ = std::fs::remove_dir_all(&root);
}

/// A page of a chat's prompts reads the log's copies of them (`store/kind_index.rs`), not the
/// log: read back from the end, the 16 prompts an open's `turnOpener` asks for walked the whole
/// log of a chat with fewer, 4 s for a 1 GB chat on a lane (Leo, 2026-11-06: "we need to have
/// things work a lot faster on load"). Its pages are the ones the read back gives, at every bound.
#[test]
fn a_page_of_prompts_reads_the_copies_not_the_log() {
    let root = std::env::temp_dir().join(format!("acpmux-prompt-page-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    // Four turns of a long command's output; a steer and a queued prompt among them.
    let mut log = codex_chat(4, 120, 85, false);
    let steer_at = log.len() / 2;
    let mut steer = log[steer_at].clone();
    (steer.kind, steer.msg) = ("user_message".into(), json!({"text": "also this", "steer": true}));
    log.insert(steer_at, steer);
    let mut queued = log[steer_at].clone();
    (queued.kind, queued.msg) = ("queued".into(), json!({"text": "next", "pad": "q".repeat(500)}));
    log.insert(steer_at, queued);
    for (n, rec) in log.iter_mut().enumerate() {
        rec.seq = n as u64 + 1;
    }
    let last = log.last().unwrap().seq;
    let writer = LocalStore::new(sessions.clone(), 256 << 10).unwrap();
    writer.save(&meta("c")).unwrap();
    let memory = crate::store::MemoryStore::default();
    memory.save(&meta("c")).unwrap();
    for rec in &log {
        writer.append("c", rec).unwrap();
        memory.append("c", rec).unwrap();
    }
    writer.flush().unwrap();
    let local = hub(Box::new(LocalStore::new(sessions.clone(), 256 << 10).unwrap()));
    // `MemoryStore` keeps no copies: its pages are read back from the end.
    let back = hub(Box::new(memory));
    // A chat's log load makes the copies (`hub/log_load.rs`).
    local.store.scan_kinds("c", crate::store::INDEXED_KINDS, &mut |_| true).unwrap();
    let log_bytes: u64 = std::fs::read_dir(sessions.join("c").join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    let prompts = EventFilter::parse(Some(&json!(["user_message"]))).unwrap();
    let r0 = read_bytes();
    let page = local.events_page("c", 0, Some(last), 16, Some(OPEN_BYTES), true, &prompts).unwrap();
    let read = read_bytes() - r0;
    assert_eq!(page.events.len(), 5, "four prompts and the steer");
    assert!(!page.has_more);
    if cfg!(target_os = "linux") {
        assert!(read < log_bytes / 4, "a page of prompts read {read} of {log_bytes} bytes");
    }
    let queue = EventFilter::parse(Some(&json!(["queued", "user_message"])))
        .unwrap()
        .omitting_superseded(true);
    let steer_seq = log.iter().find(|r| r.msg.get("steer").is_some()).unwrap().seq;
    for filter in [&prompts, &queue] {
        for (after, before, limit, max) in [
            (0, Some(last), 16, Some(OPEN_BYTES)),
            (0, None, 2, Some(OPEN_BYTES)),
            (0, Some(steer_seq), 1, None),
            (0, Some(steer_seq + 1), 16, Some(1)),
            (steer_seq, None, 16, Some(OPEN_BYTES)),
            (0, Some(2), 16, None),
        ] {
            let read = |hub: &Arc<Hub>| {
                let page = hub.events_page("c", after, before, limit, max, true, filter).unwrap();
                (page.events, page.has_more)
            };
            assert_eq!(
                read(&local),
                read(&back),
                "after {after} before {before:?} limit {limit} max {max:?}"
            );
        }
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// A hub started as a daemon starts (`Hub::new_deferred`): no chat's log is read yet, so no log
/// load has made copies of its prompts.
fn deferred_hub(sessions: &std::path::Path, segment_bytes: u64) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new_deferred(
        cfg,
        Box::new(LocalStore::new(sessions.to_path_buf(), segment_bytes).unwrap()),
        crate::mailbox::Mailbox::memory(),
    )
}

/// Writes `log` as chat `c` in segments of `segment_bytes`, numbered from 1; its bytes on disk.
fn write_chat(sessions: &std::path::Path, log: &mut [EventRecord], segment_bytes: u64) -> u64 {
    for (n, rec) in log.iter_mut().enumerate() {
        rec.seq = n as u64 + 1;
    }
    let writer = LocalStore::new(sessions.to_path_buf(), segment_bytes).unwrap();
    writer.save(&meta("c")).unwrap();
    for rec in log.iter() {
        writer.append("c", rec).unwrap();
    }
    writer.flush().unwrap();
    std::fs::read_dir(sessions.join("c").join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum()
}

/// A page of a chat's newest prompts costs its newest turns whatever state the chat's copies are
/// in (review of #40573): none yet (an open's attach asks `waitLogs: false`, ahead of the log load;
/// a cold archive takes them with the log), good ones (a log load made them), or stale ones (a
/// compaction replaced their segments, an upgrade changed their kinds, a damaged file). A segment
/// without a good copy is read back from its end, as before; one with a good copy reads the copy.
/// Every page is the same.
#[test]
fn a_page_of_newest_prompts_costs_the_newest_turns_whatever_its_copies() {
    let root = std::env::temp_dir().join(format!("acpmux-prompt-copies-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    // A long prefix of large turns, then 17 short ones: a page of 16 prompts is all in the tail.
    let mut log = codex_chat(20, 200, 85, false);
    log.extend(codex_chat(17, 2, 10, false));
    let log_bytes = write_chat(&sessions, &mut log, 64 << 10);
    // The appends copied each segment they filled (`store/segment_writer.rs`): a chat written
    // before that, or one a cold archive took its copies from, has none.
    std::fs::remove_dir_all(sessions.join("c").join(crate::store::KIND_INDEX_DIR)).unwrap();
    let all: Vec<_> = log.iter().filter(|r| r.kind == "user_message").cloned().collect();
    let newest = all[all.len() - 16..].to_vec();
    let hub = deferred_hub(&sessions, 64 << 10);
    let prompts = EventFilter::parse(Some(&json!(["user_message"]))).unwrap();
    let page = |state: &str| {
        let r0 = read_bytes();
        let page = hub.events_page("c", 0, None, 16, Some(OPEN_BYTES), true, &prompts).unwrap();
        let read = read_bytes() - r0;
        assert_eq!(page.events, newest, "{state}");
        assert!(page.has_more, "{state}");
        if cfg!(target_os = "linux") {
            assert!(read < log_bytes / 4, "{state}: the page read {read} of {log_bytes} bytes");
        }
    };
    let copies = sessions.join("c").join(crate::store::KIND_INDEX_DIR);
    assert!(!copies.exists(), "a deferred start reads no log");
    page("no copies");
    // A log load makes them (`hub/log_load.rs`).
    hub.store.scan_kinds("c", crate::store::INDEXED_KINDS, &mut |_| true).unwrap();
    page("good copies");
    for entry in std::fs::read_dir(&copies).unwrap() {
        std::fs::write(entry.unwrap().path(), b"{}\n").unwrap();
    }
    page("stale copies");
    let _ = std::fs::remove_dir_all(&root);
}

/// With good copies a page of prompts still stops where its page is full: the copies are read
/// newest first, so long pasted prompts far back cost nothing (review of #40573, F2).
#[test]
fn a_page_of_prompts_reads_its_copies_newest_first() {
    let root = std::env::temp_dir().join(format!("acpmux-prompt-newest-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    // 40 pasted prompts of 40 KB each, then 17 short turns.
    let mut log: Vec<EventRecord> = (0..40)
        .map(|n| EventRecord {
            seq: 0,
            at: 0,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": format!("paste {n} {}", "p".repeat(40 << 10))}),
            host_seq: None,
        })
        .collect();
    log.extend(codex_chat(17, 2, 10, false));
    let log_bytes = write_chat(&sessions, &mut log, 64 << 10);
    let hub = deferred_hub(&sessions, 64 << 10);
    hub.store.scan_kinds("c", crate::store::INDEXED_KINDS, &mut |_| true).unwrap();
    let prompts = EventFilter::parse(Some(&json!(["user_message"]))).unwrap();
    let r0 = read_bytes();
    let page = hub.events_page("c", 0, None, 16, Some(OPEN_BYTES), true, &prompts).unwrap();
    let read = read_bytes() - r0;
    assert_eq!(page.events.len(), 16);
    assert!(page.events.iter().all(|r| !r.msg["text"].as_str().unwrap().starts_with("paste")));
    if cfg!(target_os = "linux") {
        assert!(read < log_bytes / 4, "the page read {read} of {log_bytes} bytes");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// Bytes this thread has read (Linux `rchar`): other tests' reads are not counted.
fn read_bytes() -> u64 {
    std::fs::read_to_string("/proc/thread-self/io")
        .ok()
        .and_then(|io| {
            io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

/// A restored chat's first open, phase by phase: run with
/// `cargo test -p acpmux --release -- --ignored --nocapture cold_open_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn cold_open_perf() {
    let turns: usize =
        std::env::var("COLD_OPEN_TURNS").ok().and_then(|v| v.parse().ok()).unwrap_or(100);
    cold_opens(turns, 3, true);
}

/// A restored chat's log load reads the copies of what it reads, not its log
/// (`store/kind_index.rs`): the first start after an upgrade reads the log once, the next ones
/// a small part of it. Counted on Linux, where a thread's reads are known.
#[test]
fn a_restored_chats_log_load_reads_the_copies_not_its_log() {
    let (log_bytes, reads) = cold_opens(6, 2, false);
    if cfg!(target_os = "linux") {
        assert!(reads[0] >= log_bytes, "the first load read {} of {log_bytes} bytes", reads[0]);
        assert!(reads[1] < log_bytes / 4, "a restored load read {} of {log_bytes} bytes", reads[1]);
    }
}

/// The web pane's older page of a real chat (`direct.ts` `olderPage`: before a seq, 2,000
/// records, 1 MiB, the transcript), at each depth, `OLDER_PAGE_REPS` times: its time, the bytes
/// its read took from the log, and the records and bytes it parsed. Run over a copy of a chat's
/// folder: `OLDER_PAGE_SESSIONS=<dir holding the chat's folder> OLDER_PAGE_ID=<chat id>
/// [OLDER_PAGE_DEPTHS=0.02,0.5] cargo test -p acpmux --release -- --ignored --nocapture
/// older_page_perf`. Evict the copy from the page cache first for a cold read.
#[test]
#[ignore = "a measurement, not a check"]
fn older_page_perf() {
    let Ok(sessions) = std::env::var("OLDER_PAGE_SESSIONS") else { return };
    let id = std::env::var("OLDER_PAGE_ID").expect("OLDER_PAGE_ID");
    let reps: usize =
        std::env::var("OLDER_PAGE_REPS").ok().and_then(|v| v.parse().ok()).unwrap_or(3);
    let depths: Vec<f64> = std::env::var("OLDER_PAGE_DEPTHS")
        .unwrap_or_else(|_| "0.02,0.5".into())
        .split(',')
        .filter_map(|d| d.trim().parse().ok())
        .collect();
    let hub = deferred_hub(std::path::Path::new(&sessions), 8 << 20);
    let last = hub.store.load(&id).unwrap().expect("the chat's meta").last_seq;
    let filter = transcript(true);
    for depth in depths {
        let before = ((last as f64) * (1.0 - depth)).max(2.0) as u64;
        for rep in 0..reps {
            let (r0, l0, b0, t0) = (
                read_bytes(),
                PARSED_LINES.with(std::cell::Cell::get),
                PARSED_BYTES.with(std::cell::Cell::get),
                std::time::Instant::now(),
            );
            let page =
                hub.events_page(&id, 0, Some(before), 2000, Some(1 << 20), true, &filter).unwrap();
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!(
                "older page: before {before} (depth {depth}) rep {rep}: {ms:.1} ms, {} records, read {:.1} MB, parsed {} lines {:.1} MB",
                page.events.len(),
                (read_bytes() - r0) as f64 / 1e6,
                PARSED_LINES.with(std::cell::Cell::get) - l0,
                (PARSED_BYTES.with(std::cell::Cell::get) - b0) as f64 / 1e6,
            );
        }
    }
}

/// A raw harness line as a harness adapter logs it (`<harness>.<method>`, `codex_app_server.rs`
/// `tap_kind`, `claude_stdio` `logged_kind`), carrying `bytes` of payload.
fn raw_line(kind: &str, bytes: usize) -> EventRecord {
    let msg = json!({"jsonrpc": "2.0", "id": 7, "result": {"output": "r".repeat(bytes)}});
    EventRecord { seq: 0, at: 0, dir: "in".into(), kind: kind.into(), msg, host_seq: None }
}

/// The bytes `events` take as the log writes them.
fn page_bytes(events: &[EventRecord]) -> u64 {
    events.iter().map(|r| serde_json::to_vec(r).unwrap().len() as u64).sum()
}

/// Leo, 2026-11-16: "how about speeding up the scrolling up of chats?". An older page of a chat's
/// transcript passes raw harness lines unparsed, whatever harness wrote them: a real Codex chat's
/// `codex.response` lines (about 1.5 MB each, half its log) were each parsed and then left out,
/// and an older page took 2.7 to 7.4 s.
#[test]
fn an_older_page_parses_no_raw_harness_lines() {
    let root = std::env::temp_dir().join(format!("acpmux-older-raw-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let raw = ["codex.response", "claude.assistant", "zed9.response"];
    let mut log = Vec::new();
    for n in 0..20_000usize {
        if n % 100 == 0 {
            log.push(agent(0, "agent_message_chunk", json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("answer {n}")}})));
        } else {
            log.push(raw_line(raw[n % raw.len()], 14 << 10));
        }
    }
    write_chat(&sessions, &mut log, 8 << 20);
    let hub = deferred_hub(&sessions, 8 << 20);
    let before = log.len() as u64 / 2;
    let b0 = PARSED_BYTES.with(std::cell::Cell::get);
    let page =
        hub.events_page("c", 0, Some(before), 20, Some(1 << 20), true, &transcript(true)).unwrap();
    let parsed = PARSED_BYTES.with(std::cell::Cell::get) - b0;
    let older: Vec<u64> = log
        .iter()
        .filter(|r| r.kind == "agent_message_chunk" && r.seq < before)
        .map(|r| r.seq)
        .collect();
    let want = older[older.len() - 20..].to_vec();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want);
    let own = page_bytes(&page.events);
    assert!(parsed <= 4 * own, "the page of {own} bytes parsed {parsed} bytes");
    std::fs::remove_dir_all(&root).ok();
}

/// Pages of `log`, written as chat `c` under `sessions`, read back from before each of `befores`:
/// what each record says (two logs' seqs differ; their records' words need not).
fn transcript_pages(
    sessions: &std::path::Path,
    log: &mut [EventRecord],
    befores: &[u64],
) -> Vec<Vec<(String, String, Value)>> {
    write_chat(sessions, log, 64 << 10);
    let hub = deferred_hub(sessions, 64 << 10);
    befores
        .iter()
        .map(|before| {
            let page = hub
                .events_page("c", 0, Some(*before), 40, Some(OPEN_BYTES), true, &transcript(true))
                .unwrap();
            page.events.into_iter().map(|r| (r.dir, r.kind, r.msg)).collect()
        })
        .collect()
}

/// Raw harness lines among a Codex chat's records change no page: its pages read with them are
/// the pages read without them, record for record.
#[test]
fn raw_harness_lines_change_no_page() {
    let root = std::env::temp_dir().join(format!("acpmux-raw-pages-{}", uuid::Uuid::now_v7()));
    let mut chat = codex_chat(12, 40, 64, false);
    let mut mixed = Vec::new();
    for (n, rec) in chat.iter().enumerate() {
        mixed.push(rec.clone());
        let kind = ["codex.response", "codex.turn/diff/updated", "codex.hook/started"][n % 3];
        mixed.push(raw_line(kind, 512));
    }
    let n = chat.len() as u64;
    let befores = [n + 1, n * 3 / 4, n / 2, n / 4];
    let without = transcript_pages(&root.join("plain"), &mut chat, &befores);
    // The mixed log holds the chat's record `k` (from 1) at seq `2k - 1`.
    let mixed_befores: Vec<u64> = befores.iter().map(|b| 2 * b - 1).collect();
    let with = transcript_pages(&root.join("mixed"), &mut mixed, &mixed_befores);
    assert!(without.iter().all(|page| !page.is_empty()));
    assert_eq!(with, without);
    std::fs::remove_dir_all(&root).ok();
}

/// `runs` fresh hubs over one Codex-shaped log of `turns` turns, each loading the chat's log and
/// its open page; the log's bytes and what each load read.
fn cold_opens(turns: usize, runs: usize, print: bool) -> (u64, Vec<u64>) {
    let root = std::env::temp_dir().join(format!("acpmux-cold-open-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        let mut m = meta("c");
        m.status = crate::store::SessionStatus::Idle;
        // Each turn ends with its result, as a chat's log does (the log load reads back to it).
        let mut log = Vec::new();
        for rec in codex_chat(turns, 400, 85, false) {
            let answer = rec.kind == "agent_message_chunk";
            log.push(rec);
            if answer {
                let mut end = log.last().unwrap().clone();
                (end.dir, end.kind, end.msg) =
                    ("mux".into(), "turn_result".into(), json!({"status": "completed"}));
                log.push(end);
            }
        }
        for (n, rec) in log.iter_mut().enumerate() {
            (rec.seq, rec.at) = (n as u64 + 1, n as u64 + 1);
        }
        for rec in &log {
            writer.append("c", rec).unwrap();
        }
        m.last_seq = log.last().unwrap().seq;
        m.event_count = log.len() as u64;
        writer.save(&m).unwrap();
        writer.flush().unwrap();
    }
    let log_bytes: u64 = std::fs::read_dir(sessions.join("c").join("events"))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    // The first start after an upgrade reads the log and copies what a log load reads; the next
    // ones read the copies (`store/kind_index.rs`).
    let mut reads = Vec::new();
    for _ in 0..runs {
        let fake = crate::manifest_path("/tests/fake_agent.py");
        let mut cfg: crate::config::Config = serde_json::from_value(json!({
            "harnesses": {"fake": {"argv": ["python3", fake]}},
            "defaultHarness": "fake",
        }))
        .unwrap();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let (r0, t0) = (read_bytes(), std::time::Instant::now());
        let hub = Hub::new_deferred(
            cfg,
            Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()),
            crate::mailbox::Mailbox::memory(),
        );
        let s = hub.resolve("c").unwrap();
        let (r1, t1) = (read_bytes(), std::time::Instant::now());
        hub.load_session_log(&s);
        let (r2, t2) = (read_bytes(), std::time::Instant::now());
        let page = hub
            .events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
            .unwrap();
        let (r3, t3) = (read_bytes(), std::time::Instant::now());
        let ms = |a: std::time::Instant, b: std::time::Instant| (b - a).as_secs_f64() * 1000.0;
        reads.push(r2 - r1);
        if !print {
            continue;
        }
        println!(
            "cold open: log {:.1} MB; start {:.1} ms {:.1} MB read; chat log load {:.1} ms {:.1} MB read; open page {:.1} ms {:.1} MB read, {} records",
            log_bytes as f64 / 1e6,
            ms(t0, t1),
            (r1 - r0) as f64 / 1e6,
            ms(t1, t2),
            (r2 - r1) as f64 / 1e6,
            ms(t2, t3),
            (r3 - r2) as f64 / 1e6,
            page.events.len()
        );
    }
    let _ = std::fs::remove_dir_all(&root);
    (log_bytes, reads)
}

/// A reply whose session detail alone passes one message still fits (Astra review of #28754):
/// the records go as stubs first, then the detail's own fields, largest first, each named.
#[test]
fn a_reply_fits_one_message_whatever_holds_its_bytes() {
    let event = |seq: u64, text: &str| json!({"seq": seq, "kind": "agent_message_chunk", "msg": {"text": text}});
    let mut reply = json!({
        "session": {"sessionId": "s", "status": "idle", "configOptions": "c".repeat(MAX_REPLY_BYTES), "models": "m".repeat(5 << 20), "pending": [{"rawInput": "p".repeat(1 << 20)}]},
        "events": [event(1, "a"), event(2, &"x".repeat(3 << 20))],
        "turnOpener": event(0, "go"),
    });
    fit_reply(&mut reply);
    let bytes = serde_json::to_string(&reply).unwrap().len();
    assert!(bytes <= MAX_REPLY_BYTES, "{bytes}");
    // The large record is a stub; the small ones are as they were, never a larger stub.
    assert_eq!(reply["events"][1]["msg"]["_meta"]["acpmux"]["omitted"]["reason"], "too_large");
    assert_eq!(reply["events"][0]["msg"]["text"], "a");
    assert_eq!(reply["turnOpener"]["msg"]["text"], "go");
    // Then the largest detail field went, and only as much as the reply needed.
    let session = &reply["session"];
    assert_eq!(session["configOptions"], Value::Null);
    assert_eq!(session["models"].as_str().map(str::len), Some(5 << 20));
    assert_eq!(session["_meta"]["acpmux"]["omitted"]["fields"], json!(["configOptions"]));
    assert_eq!(
        (session["sessionId"].clone(), session["status"].clone()),
        (json!("s"), json!("idle"))
    );

    // Nor can a value the agent set in the summary (a session_info_update title) keep a chat
    // from opening: past the detail, any field but the chat's identity goes to its empty value.
    let mut titled = json!({
        "session": {"sessionId": "s", "status": "idle", "cwd": "/w", "title": "t".repeat(MAX_REPLY_BYTES), "tags": ["a"], "models": "m".repeat(1 << 20)},
        "events": [event(1, "a")],
        "turnOpener": null,
    });
    fit_reply(&mut titled);
    let bytes = serde_json::to_string(&titled).unwrap().len();
    assert!(bytes <= MAX_REPLY_BYTES, "{bytes}");
    let session = &titled["session"];
    assert_eq!(session["title"], "");
    assert_eq!(session["models"], Value::Null);
    assert_eq!(session["tags"], json!(["a"]), "a small field stays");
    assert_eq!((session["sessionId"].clone(), session["cwd"].clone()), (json!("s"), json!("/w")));
    assert_eq!(session["_meta"]["acpmux"]["omitted"]["fields"], json!(["models", "title"]));

    // Not even the agent's own session id: the receipt that carries it goes last, after every
    // other field (the title here), and the chat's sessionId stays.
    let mut receipt = json!({
        "session": {"sessionId": "s", "status": "idle", "title": "t", "sessionReceipt": {"agentSessionId": "x".repeat(MAX_REPLY_BYTES)}},
        "events": [],
        "turnOpener": null,
    });
    fit_reply(&mut receipt);
    let bytes = serde_json::to_string(&receipt).unwrap().len();
    assert!(bytes <= MAX_REPLY_BYTES, "{bytes}");
    let session = &receipt["session"];
    assert_eq!(session["sessionReceipt"], json!({}));
    assert_eq!(
        (session["sessionId"].clone(), session["status"].clone(), session["title"].clone()),
        (json!("s"), json!("idle"), json!(""))
    );
    assert_eq!(session["_meta"]["acpmux"]["omitted"]["fields"], json!(["title", "sessionReceipt"]));

    // Nor a record's envelope: an agent names its own sessionUpdate, which becomes the kind.
    let mut kind = json!({
        "session": {"sessionId": "s", "status": "idle"},
        "events": [{"seq": 7, "at": 1, "dir": "in", "kind": "k".repeat(MAX_REPLY_BYTES), "msg": {"a": 1}}],
        "turnOpener": null,
    });
    fit_reply(&mut kind);
    let bytes = serde_json::to_string(&kind).unwrap().len();
    assert!(bytes <= MAX_REPLY_BYTES, "{bytes}");
    assert_eq!(
        kind["events"][0],
        json!({"seq": 7, "at": 1, "dir": "in", "kind": "", "msg": {"a": 1}})
    );
    assert_eq!(kind["session"], json!({"sessionId": "s", "status": "idle"}));

    // A page counts a record's envelope as written: a kind of NULs is six bytes a character.
    let nuls = EventRecord {
        seq: 1,
        at: 1,
        dir: "in".into(),
        kind: format!("claude.{}", "\0".repeat(169)),
        msg: Value::Null,
        host_seq: None,
    };
    let written = serde_json::to_string(&nuls).unwrap().len();
    assert!(record_bytes(&nuls) >= written, "{} < {written}", record_bytes(&nuls));

    // A reply that fits is left exactly as it is.
    let small =
        json!({"session": {"sessionId": "s"}, "events": [event(1, "a")], "turnOpener": null});
    let mut same = small.clone();
    fit_reply(&mut same);
    assert_eq!(same, small);
}

#[test]
fn the_prompt_index_holds_every_prompt_cut_short_oldest_first() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let mut log = codex_chat(30, 4, 64, false);
    // A long pasted prompt, a steer and its id travel cut to the index's shape.
    let long = "x".repeat(10_000);
    let next = log.last().unwrap().seq + 1;
    log.push(EventRecord {
        seq: next,
        at: next,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": long, "promptId": "p-long", "images": [{"data": "AAAA"}], "pasted": [[0, 10]]}),
        host_seq: None,
    });
    log.push(EventRecord {
        seq: next + 1,
        at: next + 1,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": "steer", "steer": true, "promptId": "p-steer"}),
        host_seq: None,
    });
    for rec in &log {
        hub.store.append("c", rec).unwrap();
    }
    let all = hub.prompt_index("c", None, 5000, None).unwrap().events;
    assert_eq!(all.len(), 32);
    assert!(all.windows(2).all(|pair| pair[0].seq < pair[1].seq), "oldest first");
    assert_eq!(all[0].msg, json!({"text": "prompt 0", "reply": "answer 0"}));
    let cut = &all[30].msg;
    assert_eq!(cut["promptId"], "p-long");
    assert_eq!(cut["text"].as_str().unwrap().chars().count(), PROMPT_INDEX_TEXT_CHARS);
    assert!(cut.get("images").is_none() && cut.get("pasted").is_none());
    assert_eq!(all[31].msg["steer"], true);
    // `before` bounds it, as the pane asks for what precedes its open page.
    let older = hub.prompt_index("c", Some(all[10].seq), 5000, None).unwrap().events;
    assert_eq!(older.len(), 10);
    assert_eq!(older.last().unwrap().seq, all[9].seq);
}

/// The prompt index marks a prompt the person did not type `others` (a notice, another agent's
/// message, a line Claude Code queued by itself), so the scroll rail ticks only the person's.
/// Leo, 2026-11-27: "honestly non-user messages shouldnt appear in the scroll rail anymore."
#[test]
fn the_prompt_index_marks_prompts_the_person_did_not_type() {
    let person =
        json!({"text": "fix the rail", "_meta": {"origin": {"actor": "person", "verified": true}}});
    let notice = json!({
        "text": "[notice from glaeda-land · WARN] glaeda land: https://github.com/x",
        "_meta": {"provenance": {"kind": "notice", "to": "c"}},
    });
    let agent = json!({"text": "done", "_meta": {"provenance": {"kind": "agent_message", "from": "a", "to": "c"}}});
    let queued = json!({"text": "<task-notification>\n<task-id>t</task-id>"});
    assert!(prompt_index_msg(&person).get("others").is_none());
    assert!(prompt_index_msg(&json!({"text": "typed"})).get("others").is_none());
    for other in [notice, agent, queued] {
        assert_eq!(prompt_index_msg(&other)["others"], true, "{other}");
    }
}

/// The prompt index goes in bounded pages, newest first and oldest first within each, so its
/// cost is a page's however long the chat (goal infinite-chats: one reply of a 1 GB chat's 4,577
/// prompts took 113 ms against 0.2 ms at 1 MB). Walking `hasMore` from each page's first prompt,
/// as the rail does (direct.ts `readPromptIndex`), reads every prompt once.
#[test]
fn the_prompt_index_pages_newest_first_and_the_pages_hold_every_prompt() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    for rec in codex_chat(30, 4, 64, false) {
        hub.store.append("c", &rec).unwrap();
    }
    let all = hub.prompt_index("c", None, 5000, None).unwrap();
    assert!(!all.has_more);
    assert_eq!(all.events.len(), 30);

    // By count: the newest 7, oldest first.
    let newest = hub.prompt_index("c", None, 7, None).unwrap();
    assert!(newest.has_more);
    let seqs = |page: &EventPage| page.events.iter().map(|r| r.seq).collect::<Vec<_>>();
    assert_eq!(seqs(&newest), seqs(&all)[23..].to_vec());

    // By size: a page past `maxBytes` stops before the prompt that would pass it, and always
    // holds one.
    let one = record_bytes(&all.events[29]);
    let sized = hub.prompt_index("c", None, 5000, Some(one * 3 + one / 2)).unwrap();
    assert!(sized.has_more);
    assert_eq!(sized.events.len(), 3);
    let tiny = hub.prompt_index("c", None, 5000, Some(1)).unwrap();
    assert_eq!(tiny.events.len(), 1);
    assert!(tiny.has_more);

    // The rail's walk: each older page from the first prompt of the last, until `hasMore` ends.
    let mut walked = Vec::new();
    let mut before = None;
    loop {
        let page = hub.prompt_index("c", before, 4, None).unwrap();
        let mut ids = seqs(&page);
        ids.extend(walked);
        walked = ids;
        if !page.has_more {
            break;
        }
        before = page.events.first().map(|r| r.seq);
    }
    assert_eq!(walked, seqs(&all));

    // A page that ends exactly at the oldest prompt says there is no more.
    let last = hub.prompt_index("c", Some(all.events[4].seq), 4, None).unwrap();
    assert_eq!(seqs(&last), seqs(&all)[..4].to_vec());
    assert!(!last.has_more);
}

/// The prompt index reads the log's copies of its prompts (`store/kind_index.rs`), not the log: a
/// long chat's tool output is most of its bytes, and reading all of them held the rail's every
/// pending tick blank for 10 s on a 566 MB log, past a peer's 30 s read deadline on longer ones
/// (Leo, 2026-11-03: "the hover previews ... aren't loading past the first bits"). Each segment's
/// bytes are blanked once its copy is made: the same file and length, so only the copies still
/// hold the prompts.
#[test]
fn the_prompt_index_reads_the_logs_copies_of_its_prompts() {
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-index-copies-{}", uuid::Uuid::now_v7()));
    let store = LocalStore::new(root.clone(), 16 << 10).unwrap();
    // Two chats with the same log: a page's replies read the blanked segments raw and note that
    // they hold no prompt (`store/segment_kinds.rs`), which only a segment blanked under its copy
    // makes untrue. So the whole page and the `before` page each read a chat of their own.
    for id in ["c", "d"] {
        store.save(&meta(id)).unwrap();
        for rec in codex_chat(40, 6, 400, false) {
            store.append(id, &rec).unwrap();
        }
    }
    store.flush().unwrap();
    let hub = hub(Box::new(store));
    let all = hub.prompt_index("c", None, 5000, None).unwrap().events;
    assert_eq!(all.len(), 40);
    for id in ["c", "d"] {
        // A daemon's log load makes the copies (`hub/log_load.rs`); this scan stands for it.
        hub.store.scan_kinds(id, &["user_message"], &mut |_| true).unwrap();
        let events = root.join(id).join("events");
        let segments: Vec<_> =
            std::fs::read_dir(&events).unwrap().map(|e| e.unwrap().path()).collect();
        assert!(segments.len() > 3, "{} segments", segments.len());
        for path in &segments {
            let len = std::fs::metadata(path).unwrap().len() as usize;
            let mut blank = " ".repeat(len - 1);
            blank.push('\n');
            std::fs::OpenOptions::new()
                .write(true)
                .open(path)
                .unwrap()
                .write_all(blank.as_bytes())
                .unwrap();
        }
    }
    let read = hub.prompt_index("c", None, 5000, None).unwrap().events;
    assert_eq!(
        read.iter().map(|r| r.seq).collect::<Vec<_>>(),
        all.iter().map(|r| r.seq).collect::<Vec<_>>()
    );
    assert_eq!(read[0].msg["text"], "prompt 0");
    // `before` still bounds it.
    let older = hub.prompt_index("d", Some(all[10].seq), 5000, None).unwrap().events;
    assert_eq!(older.len(), 10);
    let _ = std::fs::remove_dir_all(&root);
}

fn prompt(seq: u64, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": text}),
        host_seq: None,
    }
}

fn chunk(seq: u64, message: &str, text: &str) -> EventRecord {
    agent(
        seq,
        "agent_message_chunk",
        json!({"sessionUpdate": "agent_message_chunk", "messageId": message, "content": {"type": "text", "text": text}}),
    )
}

/// Each prompt of the index carries the start of its turn's first agent message (`msg.reply`), its
/// chunks joined: the rail's card for an older turn shows its reply without the turn's page held
/// (RFD 0199 §1: older turns were built with `reply: []`, so their cards never opened). A tool
/// call or another message ends it, a subagent's text is not the turn's, and a prompt the agent
/// never answered in text carries no `reply`.
#[test]
fn the_prompt_index_carries_each_turns_first_reply() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();
    let long = "y".repeat(5_000);
    let mut log = vec![
        prompt(1, "first"),
        chunk(2, "m1", "Looking "),
        chunk(3, "m1", "at it."),
        agent(
            4,
            "tool_call",
            json!({"sessionUpdate": "tool_call", "toolCallId": "t", "title": "ls"}),
        ),
        chunk(5, "m2", "Done."),
        prompt(6, "second"),
        agent(
            7,
            "tool_call",
            json!({"sessionUpdate": "tool_call", "toolCallId": "u", "title": "ls"}),
        ),
        prompt(8, "no reply"),
        update_of(9, Some("sub-1"), "a subagent's words"),
        prompt(10, "long"),
        chunk(11, "m3", &long),
        chunk(12, "m3", "tail"),
    ];
    log.push(chunk(13, "m4", "later message"));
    for rec in &log {
        hub.store.append("c", rec).unwrap();
    }
    let all = hub.prompt_index("c", None, 5000, None).unwrap().events;
    assert_eq!(all.len(), 4);
    assert_eq!(all[0].msg["reply"], "Looking at it.");
    assert!(all[1].msg.get("reply").is_none(), "only a tool call: {}", all[1].msg);
    assert!(all[2].msg.get("reply").is_none(), "only a subagent's text: {}", all[2].msg);
    assert_eq!(all[3].msg["reply"].as_str().unwrap().chars().count(), PROMPT_INDEX_REPLY_CHARS);
    // An older page reads its own prompts' replies, not the newer ones'.
    let older = hub.prompt_index("c", Some(6), 5000, None).unwrap().events;
    assert_eq!(older.len(), 1);
    assert_eq!(older[0].msg["reply"], "Looking at it.");
}

/// The replies keep a page within the bytes the rail asks for (direct.ts `PROMPT_INDEX_BYTES`,
/// 256 KiB) on a 10,000-turn chat: the page holds fewer, newer prompts and says an older page
/// remains, and walking `hasMore` still reads every prompt once. And the replies' read is bounded
/// by [`PROMPT_INDEX_REPLY_SCAN_BYTES`], not by the log: on a log past it the newest prompts carry
/// theirs and the read stops.
#[test]
fn the_prompt_index_with_replies_stays_within_its_page_bytes() {
    const PAGE: usize = 256 * 1024;
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-index-replies-{}", uuid::Uuid::now_v7()));
    let store = LocalStore::new(root.clone(), 8 << 20).unwrap();
    store.save(&meta("c")).unwrap();
    let mut seq = 0;
    let reply = "r".repeat(2_000);
    let output = "o".repeat(1_000);
    for turn in 0..10_000u64 {
        seq += 1;
        store.append("c", &prompt(seq, &format!("prompt {turn}"))).unwrap();
        seq += 1;
        store
            .append("c", &agent(seq, "tool_call_update", json!({"sessionUpdate": "tool_call_update", "toolCallId": "t", "content": [{"type": "content", "content": {"type": "text", "text": output}}]})))
            .unwrap();
        seq += 1;
        store.append("c", &chunk(seq, &format!("m{turn}"), &reply)).unwrap();
    }
    store.flush().unwrap();
    let hub = hub(Box::new(store));
    let mut before = None;
    let mut seen = 0;
    let mut pages = 0;
    loop {
        let page = hub.prompt_index("c", before, 5000, Some(PAGE)).unwrap();
        let bytes: usize = page.events.iter().map(record_bytes).sum();
        assert!(bytes <= PAGE, "page {pages}: {bytes} bytes");
        seen += page.events.len();
        pages += 1;
        if pages == 1 {
            let newest = page.events.last().unwrap();
            assert_eq!(newest.msg["reply"].as_str().unwrap().len(), PROMPT_INDEX_REPLY_CHARS);
        }
        if !page.has_more {
            break;
        }
        before = page.events.first().map(|r| r.seq);
    }
    assert_eq!(seen, 10_000);
    // The whole log is ~31 MB, past the replies' budget: one unpaged read stops there.
    let all = hub.prompt_index("c", None, 20_000, None).unwrap().events;
    assert_eq!(all.len(), 10_000);
    let with = all.iter().filter(|r| r.msg.get("reply").is_some()).count();
    assert!(with > 0 && with < 10_000, "{with} replies");
    assert!(all.last().unwrap().msg.get("reply").is_some(), "the newest are read first");
    let _ = std::fs::remove_dir_all(&root);
}

/// The prompt index's cost with its replies, on a 10,000-turn chat (RFD 0199 §1): one rail page
/// (256 KiB) and the rail's whole walk.
#[test]
#[ignore = "a measurement, not a check"]
fn prompt_index_replies_perf() {
    let root = std::env::temp_dir()
        .join(format!("acpmux-prompt-index-replies-perf-{}", uuid::Uuid::now_v7()));
    let store = LocalStore::new(root.clone(), 8 << 20).unwrap();
    store.save(&meta("c")).unwrap();
    for rec in codex_chat(10_000, 8, 200, false) {
        store.append("c", &rec).unwrap();
    }
    store.flush().unwrap();
    let hub = hub(Box::new(store));
    hub.store.scan_kinds("c", &["user_message"], &mut |_| true).unwrap();
    let mut first = f64::INFINITY;
    let mut walk = f64::INFINITY;
    let mut pages = 0;
    for _ in 0..3 {
        let started = std::time::Instant::now();
        let mut page = hub.prompt_index("c", None, 5000, Some(256 * 1024)).unwrap();
        first = first.min(started.elapsed().as_secs_f64() * 1000.0);
        pages = 1;
        while page.has_more {
            let before = page.events.first().map(|r| r.seq);
            page = hub.prompt_index("c", before, 5000, Some(256 * 1024)).unwrap();
            pages += 1;
        }
        walk = walk.min(started.elapsed().as_secs_f64() * 1000.0);
    }
    println!(
        "prompt index of 10000 turns: first page {first:.1} ms; walk of {pages} pages {walk:.1} ms"
    );
    std::fs::remove_dir_all(&root).ok();
}

/// How long the rail waits for a long chat's every prompt: paging the transcript back (the pane's
/// `loadOlder`, 400 records a page) against one prompt index read.
#[test]
#[ignore = "a measurement, not a check"]
fn prompt_index_perf() {
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-index-perf-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
    writer.save(&meta("c")).unwrap();
    // 1,000 turns, each a command with 40 updates re-sending its output so far.
    for rec in codex_chat(1000, 40, 200, false) {
        writer.append("c", &rec).unwrap();
    }
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let mut paged = Vec::new();
    let mut indexed = Vec::new();
    let mut pages_read = 0;
    for _ in 0..3 {
        let started = std::time::Instant::now();
        let mut page = hub
            .events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
            .unwrap();
        let mut pages = 1;
        let mut shown = prompts(&page);
        while page.has_more {
            let before = page.events.first().map(|r| r.seq);
            page = hub
                .events_page("c", 0, before, OPEN_LIMIT, Some(256 * 1024), true, &transcript(true))
                .unwrap();
            pages += 1;
            shown += prompts(&page);
        }
        assert_eq!(shown, 1000);
        paged.push(started.elapsed().as_secs_f64() * 1000.0);
        pages_read = pages;
        let started = std::time::Instant::now();
        assert_eq!(hub.prompt_index("c", None, 5000, None).unwrap().events.len(), 1000);
        indexed.push(started.elapsed().as_secs_f64() * 1000.0);
    }
    let best = |runs: &[f64]| runs.iter().copied().fold(f64::INFINITY, f64::min);
    println!(
        "every prompt of 1000 turns: paging back {pages_read} pages {:.1} ms; prompt index 1 read {:.1} ms",
        best(&paged),
        best(&indexed)
    );
    std::fs::remove_dir_all(&root).ok();
}

/// An update of the chat's own (`sub` None) or of subagent `sub` (`_meta.acpmux.subagent`, as
/// `subagents.rs` tags it).
fn update_of(seq: u64, sub: Option<&str>, text: &str) -> EventRecord {
    let mut rec = agent(
        seq,
        "agent_message_chunk",
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}),
    );
    if let Some(sub) = sub {
        rec.msg["params"]["_meta"] = json!({"acpmux": {"subagent": sub}});
    }
    rec
}

/// A subagent pane's read of an old subagent's own records (webviews `readSubagentLog`, a forward
/// page from the start with `subagent`) parses that subagent's lines, not the chat's whole log
/// after them: opening a finished subagent of a long chat cost a parse of every later line, on
/// every page of its read (Leo, 2026-11-05: "things just don't open up fast enough on the right.
/// / links. subagents. all").
#[test]
fn a_subagent_page_parses_only_its_subagents_lines() {
    let root = std::env::temp_dir().join(format!("acpmux-subagent-page-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut seq = 0;
    let mut next = || {
        seq += 1;
        seq
    };
    let mut log = Vec::new();
    // The subagent ran early on: 20 updates among the chat's first ones.
    for n in 0..20 {
        log.push(update_of(next(), None, &format!("chat {n}")));
        log.push(update_of(next(), Some("sub-old"), &format!("sub-old {n}")));
    }
    // Then a long chat after it, with another subagent, whose words name the old one.
    for n in 0..5000 {
        let sub = (n % 7 == 0).then_some("sub-new");
        log.push(update_of(next(), sub, &format!("later {n}: \"sub-old\" is done")));
    }
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        writer.save(&meta("c")).unwrap();
        for rec in &log {
            writer.append("c", rec).unwrap();
        }
    }
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let filter = transcript(true).of_subagent(Some("sub-old"));
    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let page = hub.events_page("c", 0, None, OPEN_LIMIT, Some(256 * 1024), false, &filter).unwrap();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    let want: Vec<u64> = log
        .iter()
        .filter(|r| r.msg.pointer("/params/_meta/acpmux/subagent") == Some(&json!("sub-old")))
        .map(|r| r.seq)
        .collect();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want);
    assert!(!page.has_more);
    // Its own 20 lines, never the chat's other 5,020.
    assert!(parsed <= 20, "the page parsed {parsed} of {} lines", log.len());
    // A page past its first records reads on from there, as the pane's next page does.
    let rest =
        hub.events_page("c", want[9], None, OPEN_LIMIT, Some(256 * 1024), false, &filter).unwrap();
    assert_eq!(rest.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want[10..].to_vec());
    std::fs::remove_dir_all(&root).ok();
}

/// A subagent pane's read of an old subagent as the chat grows (the PR's Performance table): run
/// with `cargo test -p acpmux --release --lib -- --ignored --nocapture subagent_page_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn subagent_page_perf() {
    for later in [2_000usize, 20_000, 100_000] {
        let root =
            std::env::temp_dir().join(format!("acpmux-subagent-perf-{}", uuid::Uuid::now_v7()));
        let sessions = root.join("sessions");
        let mut seq = 0;
        {
            let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
            writer.save(&meta("c")).unwrap();
            for n in 0..40 {
                seq += 1;
                writer
                    .append("c", &update_of(seq, (n % 2 == 1).then_some("sub-old"), "early"))
                    .unwrap();
            }
            // About 1 KB a line, as a busy chat's updates are.
            let text = "x".repeat(900);
            for n in 0..later {
                seq += 1;
                let sub = (n % 7 == 0).then_some("sub-new");
                writer.append("c", &update_of(seq, sub, &text)).unwrap();
            }
        }
        let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
        let filter = transcript(true).of_subagent(Some("sub-old"));
        let mut runs = Vec::new();
        for _ in 0..5 {
            let started = std::time::Instant::now();
            let page = hub
                .events_page("c", 0, None, OPEN_LIMIT, Some(256 * 1024), false, &filter)
                .unwrap();
            runs.push(started.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(page.events.len(), 20);
        }
        runs.sort_by(f64::total_cmp);
        println!(
            "subagent page after {later} later lines: median {:.1} ms (min {:.1})",
            runs[2], runs[0]
        );
        std::fs::remove_dir_all(&root).ok();
    }
}

/// The subagent pane's open as `readSubagentLog` makes it: the newest page of one subagent's own
/// records, behind a long chat of the parent's and other subagents' lines. Before the newest read
/// took the forward read's byte search it parsed every line back to the subagent's records. Prints
/// p50 and p95 over `RUNS` opens per chat length and holds the newest open to its p95 budget. Run
/// with `cargo test -p acpmux --release --lib -- --ignored --nocapture subagent_newest_page_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn subagent_newest_page_perf() {
    const RUNS: usize = 40;
    // p95 budget for one newest-page open, ms: (later parent lines, budget). Release build, with
    // headroom for a loaded runner (the PR's duress table: 100k lines p95 ~117 ms with every core busy).
    const BUDGET_MS: [(usize, f64); 3] = [(2_000, 25.0), (20_000, 100.0), (100_000, 250.0)];
    let pct = |runs: &[f64], p: f64| {
        let rank = ((runs.len() as f64 * p).ceil() as usize).clamp(1, runs.len());
        runs.get(rank.saturating_sub(1)).copied().unwrap_or(f64::NAN)
    };
    let mut over = Vec::new();
    for (later, budget) in BUDGET_MS {
        let root = std::env::temp_dir()
            .join(format!("acpmux-subagent-newest-perf-{}", uuid::Uuid::now_v7()));
        let sessions = root.join("sessions");
        let mut seq = 0;
        {
            let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
            writer.save(&meta("c")).unwrap();
            for n in 0..40 {
                seq += 1;
                writer
                    .append("c", &update_of(seq, (n % 2 == 1).then_some("sub-old"), "early"))
                    .unwrap();
            }
            let text = "x".repeat(900);
            for n in 0..later {
                seq += 1;
                let sub = (n % 7 == 0).then_some("sub-new");
                writer.append("c", &update_of(seq, sub, &text)).unwrap();
            }
        }
        let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
        let filter = transcript(true).of_subagent(Some("sub-old"));
        let mut runs = Vec::new();
        for _ in 0..RUNS {
            let started = std::time::Instant::now();
            let page = hub
                .events_page("c", 0, Some(seq + 1), OPEN_LIMIT, Some(256 * 1024), true, &filter)
                .unwrap();
            runs.push(started.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(page.events.len(), 20);
        }
        runs.sort_by(f64::total_cmp);
        let (p50, p95) = (pct(&runs, 0.50), pct(&runs, 0.95));
        println!(
            "subagent newest page after {later} later lines: p50 {p50:.1} ms p95 {p95:.1} ms (n {RUNS}, budget p95 {budget:.0} ms)"
        );
        if p95 > budget {
            over.push(format!("{later} lines: p95 {p95:.1} ms > {budget:.0} ms"));
        }
        std::fs::remove_dir_all(&root).ok();
    }
    assert!(over.is_empty(), "subagent newest-page open over its p95 budget: {over:?}");
}

/// A subagent's newest page skips the chat's other lines unparsed and still holds exactly that
/// subagent's records, oldest first, as the forward page does.
#[test]
fn subagent_newest_page_matches_forward_page() {
    let root =
        std::env::temp_dir().join(format!("acpmux-subagent-newest-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut seq = 0;
    {
        let writer = LocalStore::new(sessions.clone(), 8 << 20).unwrap();
        writer.save(&meta("c")).unwrap();
        for n in 0..200 {
            seq += 1;
            let sub = match n % 3 {
                0 => Some("sub-a"),
                1 => Some("sub-b"),
                _ => None,
            };
            writer.append("c", &update_of(seq, sub, "t")).unwrap();
        }
    }
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    for omit in [false, true] {
        let filter = transcript(omit).of_subagent(Some("sub-a"));
        let forward = hub.events_page("c", 0, None, 5000, None, false, &filter).unwrap();
        let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
        let newest = hub.events_page("c", 0, Some(seq + 1), 5000, None, true, &filter).unwrap();
        let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
        // Its own 67 lines, never the other subagent's or the parent's 133.
        assert!(parsed <= 67, "the newest page parsed {parsed} lines for 67 records");
        let seqs = |p: &EventPage| p.events.iter().map(|e| e.seq).collect::<Vec<_>>();
        assert_eq!(seqs(&newest), seqs(&forward));
        assert_eq!(newest.events.len(), 67);
    }
    std::fs::remove_dir_all(&root).ok();
}

/// A Codex chat as the app server logs it: per turn a prompt, an answer, and the app server's
/// raw lines (`codex_app_server::tap_kind`): a `codex.response` of `raw_bytes` (a resumed
/// thread's answer holds its whole history) and a notification.
fn codex_raw_chat(turns: usize, raw_bytes: usize) -> Vec<EventRecord> {
    let mut out = Vec::new();
    let history = "h".repeat(raw_bytes);
    for turn in 0..turns {
        let seq = out.len() as u64;
        out.push(EventRecord {
            seq: seq + 1,
            at: 0,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": format!("prompt {turn}")}),
            host_seq: None,
        });
        out.push(EventRecord {
            seq: seq + 2,
            at: 0,
            dir: "in".into(),
            kind: "codex.response".into(),
            msg: json!({"id": turn, "result": {"thread": {"history": history}}}),
            host_seq: None,
        });
        out.push(agent(seq + 3, "agent_message_chunk", json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("answer {turn}")}})));
        out.push(EventRecord {
            seq: seq + 4,
            at: 0,
            dir: "in".into(),
            kind: "codex.thread/tokenUsage/updated".into(),
            msg: json!({"method": "thread/tokenUsage/updated", "params": {"total": turn}}),
            host_seq: None,
        });
    }
    out
}

/// A Codex chat's newest page parses its transcript records, never the app server's raw lines it
/// drops: the open of a long Codex chat parsed 84 to 148 MB of `codex.response` lines for 200
/// records, 0.5 to 12.6 s cold on a lane's daemon (Leo, 2026-11-19, ask-9720e28f94: why is it
/// this slow).
#[test]
fn a_codex_chats_open_page_parses_no_raw_app_server_lines() {
    let filter = transcript(true);
    assert!(filter.surely_skips(b"in", b"codex.response"));
    assert!(filter.surely_skips(b"in", b"codex.thread/tokenUsage/updated"));
    assert!(!filter.surely_skips(b"in", b"agent_message_chunk"));
    let root = std::env::temp_dir().join(format!("acpmux-codex-raw-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut log = codex_raw_chat(50, 4096);
    write_chat(&sessions, &mut log, 64 << 10);
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 64 << 10).unwrap()));
    let parsed_before = PARSED_LINES.with(std::cell::Cell::get);
    let page = hub.events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &filter).unwrap();
    let parsed = PARSED_LINES.with(std::cell::Cell::get) - parsed_before;
    let want: Vec<u64> =
        log.iter().filter(|r| !r.kind.starts_with("codex.")).map(|r| r.seq).collect();
    assert_eq!(page.events.iter().map(|r| r.seq).collect::<Vec<_>>(), want);
    assert!(
        parsed <= want.len() as u64,
        "the page parsed {parsed} lines for {} transcript records",
        want.len()
    );
    std::fs::remove_dir_all(&root).ok();
}

/// The newest page of a long Codex chat (the PR's Performance table): run with
/// `cargo test -p acpmux --release --lib -- --ignored --nocapture codex_raw_open_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn codex_raw_open_perf() {
    // 400 turns, each with a 256 KB raw answer: about 100 MB of raw lines behind 800 records,
    // as the lane's slow chats hold.
    let root = std::env::temp_dir().join(format!("acpmux-codex-raw-perf-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut log = codex_raw_chat(400, 256 << 10);
    let bytes = write_chat(&sessions, &mut log, 8 << 20);
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let mut runs = Vec::new();
    let mut parsed = 0;
    for _ in 0..5 {
        let before = PARSED_LINES.with(std::cell::Cell::get);
        let started = std::time::Instant::now();
        let page = hub
            .events_page("c", 0, None, OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
            .unwrap();
        runs.push(started.elapsed().as_secs_f64() * 1000.0);
        parsed = PARSED_LINES.with(std::cell::Cell::get) - before;
        assert!(!page.events.is_empty());
    }
    runs.sort_by(f64::total_cmp);
    println!(
        "codex chat of {} MB: newest page median {:.1} ms (min {:.1}), {parsed} lines parsed",
        bytes >> 20,
        runs[2],
        runs[0]
    );
    std::fs::remove_dir_all(&root).ok();
}

/// The turn opener an attach reads (`server/requests/turn_opener.rs`) costs the newest turn, not
/// the 16 newest: it stops at the first prompt that opens a turn, with copies or without
/// (goal infinite-chats, `chat_size_sweep` `/attachUs/p50` grew 1M→100M 1.59x).
#[test]
fn the_turn_opener_reads_one_turn_back_not_sixteen() {
    let root = std::env::temp_dir().join(format!("acpmux-turn-opener-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let mut log = codex_chat(20, 200, 85, false);
    let log_bytes = write_chat(&sessions, &mut log, 64 << 10);
    let opener = log.iter().rev().find(|r| r.kind == "user_message").cloned().unwrap();
    let before = log.last().unwrap().seq;
    let hub = deferred_hub(&sessions, 64 << 10);
    let opens = |r: &EventRecord| r.msg.get("steer") != Some(&Value::Bool(true));
    let read = |state: &str| {
        let r0 = read_bytes();
        let found = hub.newest_prompt_where("c", before, 16, &opens).unwrap();
        let read = read_bytes() - r0;
        assert_eq!(found.as_ref(), Some(&opener), "{state}");
        if cfg!(target_os = "linux") {
            // A turn is a twentieth of the log; 16 of them were four fifths of it.
            assert!(read < log_bytes / 6, "{state}: the opener read {read} of {log_bytes} bytes");
        }
    };
    std::fs::remove_dir_all(sessions.join("c").join(crate::store::KIND_INDEX_DIR)).unwrap();
    read("no copies");
    hub.store.scan_kinds("c", crate::store::INDEXED_KINDS, &mut |_| true).unwrap();
    read("good copies");
    // None of the newest `read` opens a turn: none, and the read stops there.
    assert_eq!(hub.newest_prompt_where("c", before, 16, &|_| false).unwrap(), None);
    let _ = std::fs::remove_dir_all(&root);
}

/// A chat of `before` parent lines of `text`, then a subagent `sub-late` that starts and writes
/// every 7th of `span` more lines. Its last seq.
fn late_subagent_chat(sessions: &std::path::Path, before: usize, span: usize, text: &str) -> u64 {
    let writer = LocalStore::new(sessions.to_path_buf(), 8 << 20).unwrap();
    writer.save(&meta("c")).unwrap();
    let mut seq = 0;
    for _ in 0..before {
        seq += 1;
        writer.append("c", &update_of(seq, None, text)).unwrap();
    }
    for n in 0..span {
        seq += 1;
        writer.append("c", &update_of(seq, (n % 7 == 0).then_some("sub-late"), text)).unwrap();
    }
    seq
}

/// The pane's read of a subagent (webviews `readSubagentLog`): its newest page, then its pages
/// forward from the log's start. The seqs it got.
fn read_pane(hub: &Hub, last: u64) -> Vec<u64> {
    let filter = transcript(true).of_subagent(Some("sub-late"));
    let newest =
        hub.events_page("c", 0, Some(last + 1), 10, Some(OPEN_BYTES), true, &filter).unwrap();
    let mut seqs: Vec<u64> = newest.events.iter().map(|e| e.seq).collect();
    if newest.has_more {
        let newest_start = seqs[0];
        let mut after = 0;
        let mut older = Vec::new();
        loop {
            let page = hub
                .events_page("c", after, None, OPEN_LIMIT, Some(OPEN_BYTES), false, &filter)
                .unwrap();
            older.extend(page.events.iter().map(|e| e.seq).filter(|s| *s < newest_start));
            match page.events.last() {
                Some(last) if page.has_more && last.seq < newest_start => after = last.seq,
                _ => break,
            }
        }
        older.extend(seqs);
        seqs = older;
    }
    seqs
}

/// Once a read proved where a subagent's records start, its next read starts there: a subagent
/// that began late in a long chat reads its own span, not the chat before it, and gets the same
/// records (ask-4646da8b19).
#[test]
fn a_late_subagents_second_read_starts_at_its_first_record() {
    let root = std::env::temp_dir().join(format!("acpmux-subagent-late-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let last = late_subagent_chat(&sessions, 3_000, 700, "parent line");
    let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
    let read = |hub: &Hub| {
        crate::store::FORWARD_READ_BYTES.with(|n| n.set(0));
        let seqs = read_pane(hub, last);
        (seqs, crate::store::FORWARD_READ_BYTES.with(std::cell::Cell::get))
    };
    let (first, first_bytes) = read(&hub);
    let (again, again_bytes) = read(&hub);
    assert_eq!(first.len(), 100);
    assert_eq!(first[0], 3_001);
    assert_eq!(again, first, "the bounded read gets the same records");
    assert!(
        again_bytes * 4 < first_bytes,
        "the second read read {again_bytes} bytes, the first {first_bytes}"
    );
    // A log whose lines read differently (a fork's history, a cut) is read whole again.
    hub.store.bump_log_stamp("c", 1).unwrap();
    let (stamped, stamped_bytes) = read(&hub);
    assert_eq!(stamped, first);
    assert!(stamped_bytes >= first_bytes / 2, "a changed log read {stamped_bytes} bytes");
    std::fs::remove_dir_all(&root).ok();
}

/// A subagent that started late in a long chat, read as the pane reads it: its first read (no
/// start known: as every read was before `subagent_starts.rs`) and a read after it. Run with
/// `cargo test -p acpmux --release --lib -- --ignored --nocapture late_subagent_read_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn late_subagent_read_perf() {
    let text = "x".repeat(900);
    for before in [20_000usize, 100_000, 200_000] {
        let root = std::env::temp_dir()
            .join(format!("acpmux-subagent-late-perf-{}", uuid::Uuid::now_v7()));
        let sessions = root.join("sessions");
        let last = late_subagent_chat(&sessions, before, 2_100, &text);
        let (mut cold, mut warm) = (Vec::new(), Vec::new());
        for _ in 0..5 {
            let hub = hub(Box::new(LocalStore::new(sessions.clone(), 8 << 20).unwrap()));
            let started = std::time::Instant::now();
            assert_eq!(read_pane(&hub, last).len(), 300);
            cold.push(started.elapsed().as_secs_f64() * 1000.0);
            let started = std::time::Instant::now();
            assert_eq!(read_pane(&hub, last).len(), 300);
            warm.push(started.elapsed().as_secs_f64() * 1000.0);
        }
        cold.sort_by(f64::total_cmp);
        warm.sort_by(f64::total_cmp);
        println!(
            "late subagent after {before} parent lines: unknown start median {:.1} ms, known start median {:.1} ms",
            cold[2], warm[2]
        );
        std::fs::remove_dir_all(&root).ok();
    }
}

/// Real-log open time of a subagent's newest page (and the old forward-from-0 read), on a copy of
/// a session dir: ACPMUX_PERF_SESSIONS (dir holding the session), ACPMUX_PERF_SESSION, ACPMUX_PERF_SUBAGENT.
#[test]
#[ignore = "a measurement on a real log"]
fn subagent_open_real_log_perf() {
    let (Ok(dir), Ok(id), Ok(sub)) = (
        std::env::var("ACPMUX_PERF_SESSIONS"),
        std::env::var("ACPMUX_PERF_SESSION"),
        std::env::var("ACPMUX_PERF_SUBAGENT"),
    ) else {
        return;
    };
    let runs_n: usize =
        std::env::var("ACPMUX_PERF_RUNS").ok().and_then(|v| v.parse().ok()).unwrap_or(10);
    let hub = hub(Box::new(LocalStore::new(std::path::PathBuf::from(dir), 8 << 20).unwrap()));
    let filter = transcript(true).of_subagent(Some(&sub));
    let pct = |runs: &mut Vec<f64>, p: f64| {
        runs.sort_by(f64::total_cmp);
        runs[((runs.len() as f64 * p).ceil() as usize).clamp(1, runs.len()) - 1]
    };
    let (mut newest, mut forward) = (Vec::new(), Vec::new());
    let mut counts = (0, 0);
    for run in 0..runs_n {
        let t = std::time::Instant::now();
        let page = hub
            .events_page(&id, 0, Some(u64::MAX), OPEN_LIMIT, Some(256 * 1024), true, &filter)
            .unwrap();
        newest.push(t.elapsed().as_secs_f64() * 1000.0);
        counts.0 = page.events.len();
        // The pre-#62227 pane: forward pages from seq 0 until none is left, drawn at the end.
        let t = std::time::Instant::now();
        let (mut after, mut n) = (0u64, 0usize);
        loop {
            let page = hub
                .events_page(&id, after, None, OPEN_LIMIT, Some(256 * 1024), false, &filter)
                .unwrap();
            n += page.events.len();
            match page.events.last() {
                Some(last) if page.has_more => after = last.seq,
                _ => break,
            }
        }
        forward.push(t.elapsed().as_secs_f64() * 1000.0);
        counts.1 = n;
        println!("RUN {run}: newest {:.1} ms forward {:.1} ms", newest[run], forward[run]);
    }
    println!(
        "REAL {id} sub {sub}: newest page p50 {:.1} ms p95 {:.1} ms ({} events); forward-from-0 whole read p50 {:.1} ms p95 {:.1} ms ({} events)",
        pct(&mut newest, 0.5),
        pct(&mut newest, 0.95),
        counts.0,
        pct(&mut forward, 0.5),
        pct(&mut forward, 0.95),
        counts.1
    );
}

/// Retroactive rescue of a legacy bloated AGY journal: repeated cumulative `subagent_progress`
/// records (with duplicated `parentMessages`) and AGY child-scoped bare tool updates must not
/// crowd out visible parent transcript rows on a byte-bounded parent page, while preserving every
/// unique `parentMessages` ID, Claude/Codex child tool records, nested AGY lifecycle records, and
/// explicit per-subagent log reads.
#[test]
fn legacy_bloated_subagent_progress_and_agy_child_tools_do_not_crowd_out_parent_pages() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();

    let child_uuid = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
    let pad = "x".repeat(4000);
    let mut seq = 0u64;
    let mut next = || {
        seq += 1;
        seq
    };

    // Parent turn 1 (older)
    hub.store.append("c", &prompt(next(), "parent prompt 1")).unwrap();
    hub.store.append("c", &chunk(next(), "m1", "parent reply 1")).unwrap();

    // 40 legacy bloated subagent_progress ticks carrying cumulative parentMessages in BOTH
    // params.update and params._meta.acpmux.subagents[0], interleaved with 40 AGY child bare tool calls.
    let mut cumulative = Vec::new();
    for tick in 0..40usize {
        if tick == 0 || tick == 20 {
            cumulative.push(json!({
                "id": format!("sub_agy:{tick}"),
                "at": 1000 + tick as u64,
                "text": format!("report {tick} {pad}")
            }));
        }
        let mut rec = agent(
            next(),
            "subagent_progress",
            json!({
                "sessionUpdate": "subagent_progress",
                "subagentSessionId": "sub_agy",
                "agentId": child_uuid,
                "tokens": (tick as u64 + 1) * 100,
                "toolUses": tick as u64 + 1,
                "elapsedMs": (tick as u64 + 1) * 1000,
                "action": format!("step {tick}"),
                "model": "gemini-3",
                "parentMessages": cumulative,
            }),
        );
        rec.msg["params"]["_meta"] = json!({
            "acpmux": {
                "subagents": [{
                    "id": "sub_agy",
                    "state": "running",
                    "agentId": child_uuid,
                    "background": true,
                    "startedAt": 1000,
                    "tokens": (tick as u64 + 1) * 100,
                    "toolUses": tick as u64 + 1,
                    "elapsedMs": (tick as u64 + 1) * 1000,
                    "action": format!("step {tick}"),
                    "model": "gemini-3",
                    "parentMessages": cumulative,
                }]
            }
        });
        hub.store.append("c", &rec).unwrap();

        let mut child_tool = agent(
            next(),
            "tool_call",
            json!({
                "sessionUpdate": "tool_call",
                "toolCallId": format!("{child_uuid}:call_{tick}"),
                "title": format!("child cmd {tick}"),
                "rawOutput": pad,
            }),
        );
        child_tool.msg["params"]["_meta"] = json!({"acpmux": {"subagent": "sub_agy"}});
        hub.store.append("c", &child_tool).unwrap();
    }

    // Claude/Codex child tool call (non-UUID toolCallId): MUST stay on parent transcript pages.
    let mut claude_child = agent(
        next(),
        "tool_call",
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "toolu_01ABC",
            "title": "Read file",
        }),
    );
    claude_child.msg["params"]["_meta"] = json!({"acpmux": {"subagent": "sub_claude"}});
    let claude_seq = claude_child.seq;
    hub.store.append("c", &claude_child).unwrap();

    // Nested AGY lifecycle tool call (carries _meta.acpmux.subagents): MUST stay on parent pages.
    let mut nested_spawn = agent(
        next(),
        "tool_call",
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{child_uuid}:invoke_nested"),
            "name": "invoke_subagent",
        }),
    );
    nested_spawn.msg["params"]["_meta"] = json!({
        "acpmux": {
            "subagent": "sub_agy",
            "subagents": [{"id": "nested_1", "parent": "sub_agy", "state": "running"}]
        }
    });
    let nested_seq = nested_spawn.seq;
    hub.store.append("c", &nested_spawn).unwrap();

    // Parent turn 2 (newest)
    hub.store.append("c", &prompt(next(), "parent prompt 2")).unwrap();
    hub.store.append("c", &chunk(next(), "m2", "parent reply 2")).unwrap();

    let page = hub
        .events_page("c", 0, Some(u64::MAX), OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
        .unwrap();

    assert!(!page.has_more, "rescued page must fit all parent turns in one 128 KiB page");
    let kinds: Vec<&str> = page.events.iter().map(|r| r.kind.as_str()).collect();
    assert_eq!(
        kinds.iter().filter(|&&k| k == "user_message").count(),
        2,
        "both parent turns must be visible in the page: {kinds:?}"
    );
    let progress_records: Vec<&EventRecord> =
        page.events.iter().filter(|r| r.kind == "subagent_progress").collect();
    assert_eq!(
        progress_records.len(),
        1,
        "only the newest non-redundant subagent_progress should survive: {}",
        progress_records.len()
    );
    assert!(
        progress_records[0].msg.pointer("/params/update/parentMessages").is_none(),
        "duplicate params.update.parentMessages should be stripped"
    );
    let kept_ids: Vec<&str> = progress_records[0]
        .msg
        .pointer("/params/_meta/acpmux/subagents/0/parentMessages")
        .and_then(Value::as_array)
        .unwrap()
        .iter()
        .filter_map(|m| m.get("id").and_then(Value::as_str))
        .collect();
    assert_eq!(kept_ids, vec!["sub_agy:0", "sub_agy:20"], "zero parentMessages lost");
    assert!(
        page.events.iter().any(|r| r.seq == claude_seq),
        "Claude/Codex child tool call must stay on parent transcript pages"
    );
    assert!(
        page.events.iter().any(|r| r.seq == nested_seq),
        "nested AGY lifecycle record with _meta.acpmux.subagents must stay on parent pages"
    );
    assert!(
        !page.events.iter().any(|r| {
            r.kind == "tool_call"
                && r.msg
                    .pointer("/params/update/toolCallId")
                    .and_then(Value::as_str)
                    .is_some_and(|id| id.starts_with(&format!("{child_uuid}:call_")))
        }),
        "ignored AGY child bare tool calls must not leak into parent transcript pages"
    );

    // Explicit subagent read STILL sees the AGY child's own tool calls.
    let sub_page = hub
        .events_page(
            "c",
            0,
            Some(u64::MAX),
            OPEN_LIMIT,
            Some(OPEN_BYTES),
            true,
            &transcript(true).of_subagent(Some("sub_agy")),
        )
        .unwrap();
    assert!(
        sub_page.events.iter().any(|r| {
            r.msg
                .pointer("/params/update/toolCallId")
                .and_then(Value::as_str)
                .is_some_and(|id| id.starts_with(&format!("{child_uuid}:call_")))
        }),
        "explicit subagent page must still return the child's own tool calls"
    );
}
