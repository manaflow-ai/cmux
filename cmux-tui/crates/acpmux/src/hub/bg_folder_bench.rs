#![cfg(acpmux_tests_hub)]
//! A timing harness for background-task folders at Leo's scale, run by hand, before and after
//! (`bg_folder.rs`): `ACPMUX_HOME=$(mktemp -d) cargo test --release -p acpmux --lib
//! bg_folder_bench -- --ignored --nocapture`.
//!
//! `ACPMUX_BG_BENCH_CHATS` chats (default 300) of `ACPMUX_BG_BENCH_TASKS` ended tasks each
//! (default 40), and one coordinator chat of `ACPMUX_BG_BENCH_BIG` (default 5,646: Leo's busiest,
//! 2026-11-23), each task with a record, a lock, an end mark and 2 KiB of output; two tasks of
//! every chat run (their runner's lock held). Legs, each timed in CPU time of the process:
//! `tick`, an idle look over every chat (`Hub::bg_running_count`, as `sessions_at_work` and
//! `in_use` do); `list`, the coordinator's `_acpmux/bg/list` (`Hub::bg_list`); and the same after
//! a new task's record lands (`list_after_start`); and the bytes of a list's reply, whole
//! (`list_reply_bytes`) and narrowed to the running tasks or one id (`BgListFilter`). `busy`:
//! 8 threads tick every chat, as row builds do (`Hub::row_inputs`), for `ACPMUX_BG_BENCH_BUSY_MS`
//! (default 3,000) while the coordinator's folder changes every 400 ms, as a busy chat's runners
//! change it; it counts the directory entries listed per look.

use super::bg_tasks::{BG_KEEP_ENDED, BG_PRUNE_AFTER_MS, BG_PRUNE_SLACK, BgRetention};
use super::*;

fn cpu_now() -> std::time::Duration {
    // SAFETY: getrusage fills the struct it is given.
    let usage = unsafe {
        let mut usage: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut usage);
        usage
    };
    let tv = |t: libc::timeval| {
        std::time::Duration::from_secs(t.tv_sec as u64)
            + std::time::Duration::from_micros(t.tv_usec as u64)
    };
    tv(usage.ru_utime) + tv(usage.ru_stime)
}

fn hub() -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// A chat's folder of `tasks` ended tasks and two running ones; the running ones' locks.
fn fill(dir: &std::path::Path, chat: &str, tasks: usize) -> Vec<cmux_file_lock::FileLock> {
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(dir.join(".generation"), "g").unwrap();
    let output = "a line of a background task's output, as a CI wait prints\n".repeat(36);
    let mut held = Vec::new();
    for n in 0..tasks + 2 {
        let id = format!("bg-{n:012x}");
        let running = n >= tasks;
        let record = crate::bg_run::Record {
            id: id.clone(),
            session_id: chat.to_owned(),
            command: format!("glaeda-gh wait pr manaflow-ai/cmux#{n} --merged"),
            cwd: "/tmp".into(),
            pid: 1,
            started_at: n as u64,
            ended_at: (!running).then_some(n as u64 + 1),
            exit_code: (!running).then_some(0),
            generation: "g".into(),
            notify: true,
            ..Default::default()
        };
        crate::bg_run::write_record(dir, &record).unwrap();
        std::fs::write(dir.join(format!("{id}.out.0")), &output).unwrap();
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(crate::bg_run::lock_path(dir, &id))
            .unwrap();
        if running {
            held.push(
                cmux_file_lock::FileLock::try_take(lock, cmux_file_lock::Kind::Exclusive).unwrap(),
            );
        } else {
            std::fs::write(crate::bg_run::notified_path(dir, &id), b"").unwrap();
        }
    }
    held
}

#[test]
#[ignore = "a timing harness, run by hand"]
fn bg_folder_bench() {
    let env = |name: &str, default: usize| {
        std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
    };
    let (chats, tasks, big) = (
        env("ACPMUX_BG_BENCH_CHATS", 300),
        env("ACPMUX_BG_BENCH_TASKS", 40),
        env("ACPMUX_BG_BENCH_BIG", 5_646),
    );
    let rounds = env("ACPMUX_BG_BENCH_ROUNDS", 5);
    assert!(std::env::var_os("ACPMUX_HOME").is_some(), "set ACPMUX_HOME to an empty folder");
    let hub = hub();
    let meta = |id: &str| -> crate::store::SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": id,
            "harness": "fake", "cwd": "/tmp", "status": "idle",
            "createdAt": 1, "updatedAt": 1_000
        }))
        .unwrap()
    };
    let mut held = Vec::new();
    let mut sessions = Vec::new();
    for n in 0..=chats {
        let id = format!("chat-{n:04}");
        let session = hub.insert_test_session(meta(&id));
        held.extend(fill(&hub.bg_dir(&session), &id, if n == 0 { big } else { tasks }));
        sessions.push(session);
    }
    // Folders written a while ago, as a daemon finds them.
    let old = std::time::SystemTime::now() - std::time::Duration::from_secs(60);
    for session in &sessions {
        std::fs::File::open(hub.bg_dir(session)).unwrap().set_modified(old).unwrap();
    }
    let coordinator = sessions[0].clone();
    let files: usize =
        sessions.iter().map(|s| std::fs::read_dir(hub.bg_dir(s)).unwrap().count()).sum();
    let leg = |label: &str, run: &dyn Fn() -> usize| {
        let expect = run();
        let (cpu0, wall0) = (cpu_now(), std::time::Instant::now());
        for _ in 0..rounds {
            assert_eq!(run(), expect, "{label}: the answer changed");
        }
        let per = |d: std::time::Duration| d.as_secs_f64() * 1000.0 / rounds as f64;
        println!(
            "BG_FOLDER_BENCH {label} chats={} big={big} tasks={tasks} files={files} rounds={rounds} \
             answer={expect} cpu_ms_per_call={:.2} wall_ms_per_call={:.2}",
            chats + 1,
            per(cpu_now() - cpu0),
            per(wall0.elapsed()),
        );
    };
    leg("tick", &|| sessions.iter().map(|s| hub.bg_running_count(s)).sum());
    let list = || hub.bg_list(&coordinator)["tasks"].as_array().map_or(0, Vec::len);
    leg("list", &list);
    // What the daemon answers a list over the socket: the views, then their JSON bytes. `running`
    // and `ids` are the hooks' narrowed asks (`BgListFilter`).
    let reply = |filter: &BgListFilter| {
        let v = hub.bg_list_where(&coordinator, &BgScope::Every, filter);
        serde_json::to_vec(&v).unwrap().len()
    };
    leg("list_reply_bytes", &|| reply(&BgListFilter::default()));
    leg("list_running_reply_bytes", &|| reply(&BgListFilter { running: true, ids: None }));
    let one = BgListFilter { running: false, ids: Some([format!("bg-{:012x}", big / 2)].into()) };
    leg("list_id_reply_bytes", &|| reply(&one));
    // A start lands a record: the coordinator's folder changed since the last look.
    let dir = hub.bg_dir(&coordinator);
    let started = std::cell::Cell::new(0usize);
    leg("list_after_start", &|| {
        let n = started.get();
        started.set(n + 1);
        let record = crate::bg_run::Record {
            id: format!("bg-new{n:06}"),
            generation: "g".into(),
            started_at: u64::MAX,
            ended_at: Some(1),
            ..Default::default()
        };
        crate::bg_run::write_record(&dir, &record).unwrap();
        list() - n
    });
    busy(&hub, &sessions, &dir, env("ACPMUX_BG_BENCH_BUSY_MS", 3_000) as u64, files);
    // The kept bound (`Hub::bg_prune_ended`): the same list once the folder holds only the
    // newest `BG_KEEP_ENDED` ended tasks.
    let removed = hub.bg_prune_ended(&dir, u64::MAX);
    println!("BG_FOLDER_BENCH pruned removed={removed}");
    leg("list_after_prune", &list);
    leg("list_reply_bytes_after_prune", &|| reply(&BgListFilter::default()));
    drop(held);
}

/// A folder past the kept bound loses its oldest told, old, ended tasks' files, keeps a
/// workflow's (`.claim`) and the running ones, and a second pass inside the slack does nothing.
#[test]
fn ended_tasks_past_the_bound_are_pruned_oldest_first() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("bg");
    let ended = BG_KEEP_ENDED + BG_PRUNE_SLACK + 100;
    let held = fill(&dir, "chat", ended);
    std::fs::write(dir.join(format!("bg-{:012x}.claim", 0)), b"").unwrap();
    // A told task that ended a minute ago stays, whatever the count.
    let fresh = 1;
    let hub = hub();
    let now = (ended as u64 + 1) + BG_PRUNE_AFTER_MS;
    let mut recent = crate::bg_run::read_record(&dir, &format!("bg-{fresh:012x}")).unwrap();
    recent.ended_at = Some(now - 60_000);
    crate::bg_run::write_record(&dir, &recent).unwrap();
    let removed = hub.bg_prune_ended(&dir, now);
    // `ended - BG_KEEP_ENDED` oldest, less the claimed one; the fresh one sorts newest.
    assert_eq!(removed, ended - BG_KEEP_ENDED - 1);
    let has = |n: usize, ext: &str| dir.join(format!("bg-{n:012x}.{ext}")).exists();
    assert!(has(0, "json") && has(0, "out.0"), "a workflow's task stays");
    assert!(has(fresh, "json"), "a task that ended within the hour stays");
    for n in 2..=ended - BG_KEEP_ENDED {
        for ext in ["json", "out.0", "notified", "lock"] {
            assert!(!has(n, ext), "bg-{n:012x}.{ext} is pruned");
        }
    }
    for n in ended - BG_KEEP_ENDED + 1..ended + 2 {
        assert!(has(n, "json"), "bg-{n:012x} is among the newest or running");
    }
    assert_eq!(hub.bg_prune_ended(&dir, now), 0, "inside the slack, nothing to do");
    drop(held);
}

/// A retention file (`BgRetention`) bounds a folder by count and by age: a folder under the
/// shipped count loses its told, ended tasks past the age, keeps the younger ones, a workflow's
/// (`.claim`) and the running ones; without the file nothing past the shipped bound goes.
#[test]
fn ended_tasks_past_the_retention_age_or_count_are_pruned() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("bg");
    let tasks = 40;
    let held = fill(&dir, "chat", tasks);
    std::fs::write(dir.join(format!("bg-{:012x}.claim", 3)), b"").unwrap();
    let hub = hub();
    let day = 24 * 3_600_000;
    // Task n ended at n + 1: give the newest ten an end within the day.
    let now = 10 * day;
    for n in tasks - 10..tasks {
        let id = format!("bg-{n:012x}");
        let mut r = crate::bg_run::read_record(&dir, &id).unwrap();
        r.ended_at = Some(now - 2 * BG_PRUNE_AFTER_MS);
        crate::bg_run::write_record(&dir, &r).unwrap();
    }
    assert_eq!(hub.bg_prune_ended_with(&dir, now, BgRetention::default()), 0, "the shipped bound");
    // The file's form; a bad age or a bad file is the default.
    let read = |text: &str| {
        std::fs::write(home.path().join(BgRetention::FILE), text).unwrap();
        BgRetention::read(home.path())
    };
    assert_eq!(
        read(r#"{"maxAgeHours": 24}"#),
        BgRetention { keep: BG_KEEP_ENDED, max_age_ms: Some(day) }
    );
    assert_eq!(
        read(r#"{"maxAgeHours": 0.01}"#).max_age_ms,
        Some(BG_PRUNE_AFTER_MS),
        "never under the floor"
    );
    assert_eq!(read(r#"{"maxAgeHours": -1}"#), BgRetention::default());
    assert_eq!(read("not json"), BgRetention::default());
    assert_eq!(read(r#"{"keepEnded": 5}"#), BgRetention { keep: 5, max_age_ms: None });
    // By age: every task that ended over a day ago, less the claimed one.
    let by_age = read(r#"{"maxAgeHours": 24}"#);
    assert_eq!(hub.bg_prune_ended_with(&dir, now, by_age), tasks - 10 - 1);
    let has = |n: usize| dir.join(format!("bg-{n:012x}.json")).exists();
    assert!(has(3), "a workflow's task stays");
    for n in (0..tasks - 10).filter(|n| *n != 3) {
        assert!(!has(n), "bg-{n:012x} ended over a day ago");
        assert!(!dir.join(format!("bg-{n:012x}.out.0")).exists());
    }
    for n in tasks - 10..tasks + 2 {
        assert!(has(n), "bg-{n:012x} is young or running");
    }
    assert_eq!(hub.bg_prune_ended_with(&dir, now, by_age), 0, "nothing more to do");
    // By count: the newest four of the young ones stay, with the claimed and the running.
    let by_count = BgRetention { keep: 4, max_age_ms: Some(day) };
    assert_eq!(hub.bg_prune_ended_with(&dir, now, by_count), 6);
    assert_eq!((0..tasks + 2).filter(|n| has(*n)).count(), 1 + 4 + 2);
    drop(held);
}

/// The `busy` leg: looks from 8 threads while one folder keeps changing.
fn busy(hub: &Hub, sessions: &[Arc<Session>], dir: &std::path::Path, ms: u64, files: usize) {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed};
    let looks = AtomicUsize::new(0);
    let stop = AtomicBool::new(false);
    let listed0 = super::bg_folder::listed_total();
    let (cpu0, wall0) = (cpu_now(), std::time::Instant::now());
    let mut changes = 0usize;
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                while !stop.load(Relaxed) {
                    for session in sessions {
                        hub.bg_running_count(session);
                    }
                    looks.fetch_add(sessions.len(), Relaxed);
                }
            });
        }
        while wall0.elapsed() < std::time::Duration::from_millis(ms) {
            std::thread::sleep(std::time::Duration::from_millis(400));
            let record = crate::bg_run::Record {
                id: format!("bg-busy{changes:06}"),
                generation: "g".into(),
                started_at: u64::MAX,
                ended_at: Some(1),
                ..Default::default()
            };
            crate::bg_run::write_record(dir, &record).unwrap();
            changes += 1;
        }
        stop.store(true, Relaxed);
    });
    let looks = looks.load(Relaxed).max(1);
    let listed = super::bg_folder::listed_total() - listed0;
    println!(
        "BG_FOLDER_BENCH busy chats={} files={files} ms={ms} changes={changes} looks={looks} \
         entries_listed={listed} entries_per_look={:.2} cpu_ms={:.0} cpu_us_per_look={:.2}",
        sessions.len(),
        listed as f64 / looks as f64,
        (cpu_now() - cpu0).as_secs_f64() * 1000.0,
        (cpu_now() - cpu0).as_secs_f64() * 1e6 / looks as f64,
    );
}
