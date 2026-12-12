#![cfg(acpmux_tests_hub)]
//! A bench of the peer snapshot copies (`peer_snapshot.rs`, `peer_snapshot/warm.rs`), the same
//! test before and after a change to them (cosmic-gray, 2026-11-30: 80 copy files and 12.5 MB
//! written in 30 s; 1,959 samples in `warm_round`, 1,515 in `peer_rows`). `#[ignore]`d; run it:
//!
//! `ACPMUX_TEST_SHARD=hub cargo test --release -p acpmux --lib -- peer_snapshot_bench --ignored --nocapture --test-threads=1`
//!
//! It prints one line, `BENCH {...}`:
//!
//! - `writes`: chats of one peer are kept as a forwarded page keeps them (`Hub::capture_peer_page`),
//!   grown first, then `rounds` rounds where each chat gains `records` records (its row moves on
//!   too) and the store writes (`flush_now`), then as many rounds with no change. Per round: bytes
//!   that reached `peer-snapshots/` (a file of a new inode counts whole, one that grew in place
//!   counts what it grew), files written, and the process's CPU ms (`getrusage`). These are the
//!   test build's bounds (`SESSION_BYTES` 16 KB, `TOTAL_BYTES` 40 KB): a copy here is ~10 KB, not
//!   the ~130 KB live; what a round writes per chat compared with the copy's size is the measure.
//! - `rows`: a peer listing `rows_n` open chats with live-sized rows (tools and `timeBreakdown`,
//!   20-45 KB each); one warm round's row step (`Hub::peer_rows`), timed over `row_rounds`
//!   rounds: µs a round and allocations a round (Linux).

use crate::hub::*;
use std::collections::HashMap;
use std::os::unix::fs::MetadataExt as _;

const PEER: &str = "bench-box";
const GEN: u64 = 42;

fn env(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

fn cpu_ms() -> f64 {
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    let ms = |t: libc::timeval| t.tv_sec as f64 * 1e3 + t.tv_usec as f64 / 1e3;
    ms(usage.ru_utime) + ms(usage.ru_stime)
}

/// Every file under `dir`: its inode, size and mtime.
fn files(dir: &Path) -> HashMap<PathBuf, (u64, u64, i64, i64)> {
    let mut out = HashMap::new();
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&d) else { continue };
        for e in entries.flatten() {
            let Ok(m) = std::fs::symlink_metadata(e.path()) else { continue };
            if m.is_dir() {
                stack.push(e.path());
            } else {
                out.insert(e.path(), (m.ino(), m.len(), m.mtime(), m.mtime_nsec()));
            }
        }
    }
    out
}

/// Files written between `before` and `after`, and the bytes that reached the disk for them.
fn written(
    before: &HashMap<PathBuf, (u64, u64, i64, i64)>,
    after: &HashMap<PathBuf, (u64, u64, i64, i64)>,
) -> (u64, u64) {
    let (mut n, mut bytes) = (0, 0);
    for (path, now) in after {
        match before.get(path) {
            Some(was) if was == now => {}
            Some(was) if was.0 == now.0 && now.1 >= was.1 => {
                n += 1;
                bytes += now.1 - was.1;
            }
            _ => {
                n += 1;
                bytes += now.1;
            }
        }
    }
    (n, bytes)
}

fn hub_at(dir: &Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64
}

/// A row of about `bytes` bytes, as a fleet host lists one: most of it `tools` and `timeBreakdown`.
fn row(mux: &str, last_seq: u64, updated: u64, bytes: usize) -> Value {
    let tools: Vec<Value> = (0..bytes / 2 / 200)
        .map(|i| json!({"name": format!("tool_{i}"), "description": "x".repeat(160)}))
        .collect();
    let breakdown: Vec<Value> = (0..bytes / 2 / 80)
        .map(|i| json!({"kind": "model", "ms": i, "label": "y".repeat(50)}))
        .collect();
    json!({"sessionId": mux, "name": mux, "status": "running", "createdAt": GEN,
           "lastSeq": last_seq, "updatedAt": updated, "turn": {"startedAt": updated},
           "cwd": "/home/me/src/project", "title": format!("work on {mux}"),
           "tools": tools, "timeBreakdown": breakdown})
}

/// A ~2 KB row kept in a copy's head (tools and `timeBreakdown` are left out of it anyway).
fn small_row(mux: &str, last_seq: u64, updated: u64) -> Value {
    json!({"sessionId": mux, "name": mux, "status": "running", "createdAt": GEN,
           "lastSeq": last_seq, "updatedAt": updated, "turn": {"startedAt": updated},
           "cwd": "/home/me/src/project", "title": format!("work on {mux}"),
           "summaryText": "z".repeat(1800)})
}

/// A ~300-byte transcript record.
fn rec(mux: &str, seq: u64) -> Value {
    json!({"sessionId": mux, "seq": seq, "at": seq, "dir": "in", "kind": "agent_message_chunk",
           "msg": {"text": format!("{seq} {}", "w".repeat(220))}})
}

#[test]
#[ignore = "bench: run with --ignored --nocapture"]
fn peer_snapshot_bench() {
    use crate::peer::PeerNotice;
    let chats = env("BENCH_CHATS", 2);
    let grow = env("BENCH_GROW", 30) as u64;
    let rounds = env("BENCH_ROUNDS", 8);
    let per_round = env("BENCH_RECORDS", 1) as u64;
    let rows_n = env("BENCH_ROWS", 200);
    let row_rounds = env("BENCH_ROW_ROUNDS", 1000);

    let dir = cmux_unix_socket::short_test_dir("acpmux-psb");
    let snapshots = dir.path().join("peer-snapshots");
    let hub = hub_at(dir.path());
    let (tx, _rx) = tokio::sync::mpsc::channel(8);
    let peer = crate::peer::Peer::new(PEER, "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert(PEER.to_owned(), peer.clone());
    let on = (PEER, peer.generation, peer.link_epoch(), Some(GEN));
    let muxes: Vec<String> = (0..chats).map(|i| format!("m{i}")).collect();
    let list = |hub: &Arc<Hub>, last: u64| {
        let rows = muxes.iter().map(|m| small_row(m, last, now_ms())).collect();
        hub.apply_peer_notice(PEER, peer.generation, PeerNotice::sessions_from_values(rows));
    };

    // Grown first: a newest page of `grow` records each.
    list(&hub, grow);
    for mux in &muxes {
        let newest = json!({"beforeSeq": 9_007_199_254_740_991_u64, "limit": 400,
                            "kinds": ["transcript"]});
        let page = json!({"events": (1..=grow).map(|s| rec(mux, s)).collect::<Vec<_>>(),
                          "hasMore": false, "lastSeq": grow, "pageThrough": grow, "createdAt": GEN});
        hub.capture_peer_page(on, (mux, true), &newest, &page);
    }
    hub.peer_snapshots.flush_now();
    let copy_bytes: u64 =
        files(&snapshots).values().map(|f| f.1).sum::<u64>() / chats.max(1) as u64;

    let mut last = grow;
    let mut round = |hub: &Arc<Hub>, change: bool| -> (u64, u64, f64) {
        let before = files(&snapshots);
        let cpu = cpu_ms();
        if change {
            let from = last + 1;
            last += per_round;
            list(hub, last);
            for mux in &muxes {
                let after = json!({"afterSeq": from - 1, "limit": 400, "kinds": ["transcript"]});
                let page = json!({"events": (from..=last).map(|s| rec(mux, s)).collect::<Vec<_>>(),
                                  "hasMore": false, "lastSeq": last, "pageThrough": last,
                                  "createdAt": GEN});
                hub.capture_peer_page(on, (mux, true), &after, &page);
            }
        }
        hub.peer_snapshots.flush_now();
        let cpu = cpu_ms() - cpu;
        let (n, bytes) = written(&before, &files(&snapshots));
        (n, bytes, cpu)
    };
    let mut sum = |change: bool| {
        let (mut n, mut bytes, mut cpu) = (0, 0, 0.0);
        for _ in 0..rounds {
            let (a, b, c) = round(&hub, change);
            (n, bytes, cpu) = (n + a, bytes + b, cpu + c);
        }
        let r = rounds.max(1) as f64;
        json!({"files_per_round": n as f64 / r, "bytes_per_round": bytes as f64 / r,
               "cpu_ms_per_round": cpu / r})
    };
    let changed = sum(true);
    let unchanged = sum(false);

    // The warm round's row step on a peer listing `rows_n` live-sized rows.
    let rows_peer = "rows-box";
    let (tx, _rx2) = tokio::sync::mpsc::channel(8);
    let big = crate::peer::Peer::new(rows_peer, "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert(rows_peer.to_owned(), big.clone());
    let at = now_ms();
    let rows: Vec<Value> = (0..rows_n)
        .map(|i| row(&format!("r{i}"), 50 + i as u64, at - i as u64, 20_000 + (i % 6) * 5_000))
        .collect();
    let row_bytes = rows.iter().map(|r| r.to_string().len()).sum::<usize>() / rows_n.max(1);
    hub.apply_peer_notice(rows_peer, big.generation, PeerNotice::sessions_from_values(rows));
    // BENCH-ROWS-STEP: the one call to keep in step with `Hub::peer_rows` (`warm.rs`).
    let step = |hub: &Hub| -> usize { rows_step(hub, rows_peer) };
    assert_eq!(step(&hub), rows_n, "every row is one a round may read");
    let started = Instant::now();
    let cpu = cpu_ms();
    #[cfg(target_os = "linux")]
    let ((), allocs) = crate::hub::peer_snapshot::thread_allocations(|| {
        for _ in 0..row_rounds {
            std::hint::black_box(step(&hub));
        }
    });
    #[cfg(not(target_os = "linux"))]
    let allocs = {
        for _ in 0..row_rounds {
            std::hint::black_box(step(&hub));
        }
        0usize
    };
    let wall_us = started.elapsed().as_secs_f64() * 1e6 / row_rounds.max(1) as f64;
    let cpu_us = (cpu_ms() - cpu) * 1e3 / row_rounds.max(1) as f64;

    let out = json!({
        "build": if cfg!(debug_assertions) { "debug" } else { "release" },
        "os": std::env::consts::OS,
        "writes": {"chats": chats, "records_per_round": per_round, "rounds": rounds,
                   "copy_bytes": copy_bytes, "changed": changed, "unchanged": unchanged},
        "rows": {"rows": rows_n, "row_bytes": row_bytes, "rounds": row_rounds,
                 "us_per_round": wall_us, "cpu_us_per_round": cpu_us,
                 "allocs_per_round": allocs as f64 / row_rounds.max(1) as f64},
    });
    println!("BENCH {out}");
}

/// What `Hub::peer_rows` (`warm.rs`) does for a round, as of 6e60bc03: every row a plan may read,
/// parsed whole. Keep it in step with `Hub::peer_rows`; answers how many rows it gave.
fn rows_step(hub: &Hub, peer: &str) -> usize {
    let rows = hub.remote_sessions.read();
    let now = now_ms();
    let out: Vec<Value> = rows
        .of_peer(peer)
        .map(|(_, r)| &r.summary)
        .filter(|s| {
            !matches!(s.status(), Some("closed" | "unreachable"))
                && !s.stale()
                && s.created_at().is_some()
                && s.updated_ms().saturating_add(86_400_000) >= now
        })
        .map(PeerRow::value)
        .collect();
    out.len()
}
