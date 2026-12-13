//! The chat watch of an idle home, seeded as the fleet idle bench seeds one
//! (`scripts/cmux-next/idle_cpu.py`, `seed_history` and its writer): a Codex state database in WAL
//! mode beside its rollouts, Claude Code transcripts, and one writer outside the daemon that
//! updates a Codex row and appends a transcript line once a second. On fleet Macs an idle daemon's
//! chat watch thread woke about 90 times a second there (2026-12-06, cmux23, `thread_wakes`):
//! each write may reach the thread a few times, never tens of times.

use super::*;
use crate::chats::{ChatService, ChatSources};
use std::io::Write as _;

const CHATS: usize = 40;
const WRITES: usize = 8;

fn seed(home: &Path) -> Vec<PathBuf> {
    let codex = home.join(".codex");
    let day = codex.join("sessions/2026/12/06");
    std::fs::create_dir_all(&day).unwrap();
    let mut transcripts = Vec::new();
    let db = rusqlite::Connection::open(codex.join("state_5.sqlite")).unwrap();
    db.pragma_update(None, "journal_mode", "wal").unwrap();
    db.execute_batch(
        "create table threads (id text primary key, rollout_path text not null, created_at integer \
         not null, updated_at integer not null, source text, cwd text not null, title text not null, \
         has_user_event integer not null default 0, archived integer not null default 0, \
         first_user_message text not null default '', created_at_ms integer, updated_at_ms integer, \
         preview text not null default '', name text, originator text); \
         create table thread_spawn_edges (parent_thread_id text not null, child_thread_id text not \
         null primary key, status text not null);",
    )
    .unwrap();
    for i in 0..CHATS {
        let project = format!("/Users/dev/work/p{}", i % 8);
        let sid = format!("1a000000-0000-4000-8000-{i:012}");
        let folder = home.join(".claude/projects").join(project.replace('/', "-"));
        std::fs::create_dir_all(&folder).unwrap();
        let transcript = folder.join(format!("{sid}.jsonl"));
        std::fs::write(
            &transcript,
            format!(
                "{{\"type\":\"user\",\"isSidechain\":false,\"cwd\":\"{project}\",\"sessionId\":\"{sid}\",\
                 \"timestamp\":\"2026-12-06T01:00:00.000Z\",\"message\":{{\"role\":\"user\",\"content\":\"chat {i}\"}}}}\n"
            ),
        )
        .unwrap();
        transcripts.push(transcript);
        let cid = format!("2b000000-0000-4000-8000-{i:012}");
        let rollout = day.join(format!("rollout-2026-12-06T01-00-00-{cid}.jsonl"));
        std::fs::write(
            &rollout,
            format!(
                "{{\"timestamp\":\"2026-12-06T01:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{{\"id\":\"{cid}\",\
                 \"timestamp\":\"2026-12-06T01:00:00.000Z\",\"cwd\":\"{project}\",\"originator\":\"codex_cli_rs\"}}}}\n"
            ),
        )
        .unwrap();
        db.execute(
            "insert into threads (id, rollout_path, created_at, updated_at, source, cwd, title, \
             has_user_event, first_user_message, created_at_ms, updated_at_ms, preview, originator) \
             values (?1, ?2, 1765000000, 1765000000, 'cli', ?3, ?4, 1, ?4, 1765000000000, \
             1765000000000, ?4, 'codex_cli_rs')",
            rusqlite::params![cid, rollout.to_string_lossy(), project, format!("codex chat {i}")],
        )
        .unwrap();
    }
    // The seeding writer ends without closing (the bench kills it): its -wal and -shm stay.
    std::mem::forget(db);
    transcripts
}

fn counts(service: &ChatService) -> (u64, u64, serde_json::Value) {
    let state = crate::chats::lock(&service.state);
    let stats = &state.watcher.as_ref().expect("the chat watch runs").stats;
    (stats.messages(), stats.passes(), stats.view())
}

#[test]
fn an_idle_home_with_one_writer_wakes_the_chat_watch_only_for_its_writes() {
    let tmp = tempfile::tempdir_in("/tmp").unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let home = base.join("home");
    let transcripts = seed(&home);
    let service = ChatService::start(ChatSources {
        home: home.clone(),
        acpmux_home: base.join("acpmux"),
        env: Arc::new(|_| None),
        launch_roots: Vec::new(),
        user_roots: Vec::new(),
    });
    // A running Codex holds its database open and writes it about once a second.
    let writer = rusqlite::Connection::open(home.join(".codex/state_5.sqlite")).unwrap();
    std::thread::sleep(Duration::from_secs(2));
    let (messages_before, passes_before, _) = counts(&service);
    let started = Instant::now();
    for n in 0..WRITES {
        let id = format!("2b000000-0000-4000-8000-{:012}", n % CHATS);
        writer
            .execute(
                "update threads set updated_at = ?1, updated_at_ms = ?2 where id = ?3",
                rusqlite::params![1765000000 + n as i64, 1765000000000i64 + n as i64, id],
            )
            .unwrap();
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcripts[n * 7 % transcripts.len()])
            .unwrap();
        writeln!(
            file,
            "{{\"type\":\"assistant\",\"isSidechain\":false,\"timestamp\":\"2026-12-06T01:00:00.000Z\",\
             \"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"step {n}\"}}]}}}}"
        )
        .unwrap();
        std::thread::sleep(Duration::from_secs(1));
    }
    std::thread::sleep(Duration::from_secs(2));
    let (messages, passes, view) = counts(&service);
    let (messages, passes) = (messages - messages_before, passes - passes_before);
    let secs = started.elapsed().as_secs_f64();
    eprintln!(
        "chat watch over {secs:.1} s and {WRITES} writes: {messages} messages ({:.1}/s), {passes} \
         passes; {view}",
        messages as f64 / secs
    );
    // Each write: a Codex database change (the -wal grows, maybe the file itself) and a
    // transcript line, a few messages at most; the index passes coalesce them.
    assert!(
        messages <= (WRITES * 6) as u64,
        "the chat watch got {messages} messages for {WRITES} writes: {view}"
    );
    assert!(passes <= (WRITES * 3) as u64, "{passes} index passes for {WRITES} writes: {view}");
    drop(writer);
    drop(service);
}
