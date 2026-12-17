//! A run of changed peer rows under one taking of the rows writer lock (`peers/changes.rs`):
//! the table it leaves is the one applying each alone leaves, and the lock is taken once a run,
//! not once a row (sessions-2000-attached: 2000 takings by 16 shards were a round's serial step).

use super::*;
use crate::hub::remote_table::under_writer;
use crate::peer::{Peer, PeerNotice};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

const PEERS: usize = 4;
const ROWS: usize = 500;

fn setup() -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap())
}

fn row(session: usize, updated: usize) -> Value {
    json!({
        "sessionId": format!("s{session}"),
        "name": format!("lane-{session}"),
        "status": if updated.is_multiple_of(3) { "idle" } else { "running" },
        "createdAt": 1,
        "updatedAt": updated,
        "cwd": "/home/agent/Projects/checkouts/repo/lane--some-branch-name",
        "title": format!("turn {updated}"),
    })
}

fn linked() -> (Arc<Hub>, Vec<Arc<Peer>>) {
    let hub = setup();
    let mut linked = Vec::new();
    for n in 0..PEERS {
        let name = format!("peer-{n}");
        let peer = Peer::new(&name, "ws://127.0.0.1:9", None, None, hub.peer_notices.clone());
        hub.peers.lock().unwrap().insert(name.clone(), peer.clone());
        let list = (0..ROWS).map(|s| row(s, 1)).collect();
        hub.apply_peer_notice(&name, peer.generation, PeerNotice::sessions_from_values(list));
        linked.push(peer);
    }
    (hub, linked)
}

/// A round: every session of every peer changes once, peers interleaved as their notices come.
fn round(peers: &[Arc<Peer>], turn: usize) -> Vec<(String, u64, PeerNotice)> {
    (0..ROWS)
        .flat_map(|s| {
            peers.iter().map(move |p| {
                let session = row(s, turn + s);
                (
                    p.name.clone(),
                    p.generation,
                    PeerNotice::SessionChanged {
                        session: std::sync::Arc::new(session),
                        kind: "status".into(),
                        seq: 0,
                    },
                )
            })
        })
        .collect()
}

fn table(hub: &Hub) -> BTreeMap<String, (String, String)> {
    hub.remote_sessions
        .read()
        .iter()
        .map(|(id, r)| (id.clone(), (r.peer.clone(), r.summary.text())))
        .collect()
}

#[test]
fn a_run_of_changed_rows_takes_the_writer_lock_once_and_leaves_what_each_alone_leaves() {
    let (alone, alone_peers) = linked();
    let (runs, run_peers) = linked();
    assert_eq!(table(&alone), table(&runs));
    for turn in [2, 10] {
        under_writer::take();
        let notices = round(&alone_peers, turn);
        let count = notices.len() as u64;
        for (peer, generation, notice) in notices {
            assert!(alone.batchable_change(&peer, &notice).is_some());
            alone.apply_peer_notice(&peer, generation, notice);
        }
        let held_alone = under_writer::take().holds;
        assert!(held_alone >= count, "each alone takes the lock: {held_alone} < {count}");

        let mut notices = round(&run_peers, turn).into_iter().peekable();
        let mut held_runs = 0;
        while notices.peek().is_some() {
            let chunk: Vec<_> = notices.by_ref().take(CHANGES_PER_HOLD).collect();
            let len = chunk.len();
            under_writer::take();
            let applied = runs.apply_session_changes(chunk);
            held_runs += under_writer::take().holds;
            assert_eq!(applied.len(), len);
            for change in applied {
                runs.session_change_announce(change);
            }
        }
        let chunks = count.div_ceil(CHANGES_PER_HOLD as u64);
        assert_eq!(held_runs, chunks, "one writer hold a run of {count} changes");
        assert_eq!(table(&alone), table(&runs), "turn {turn}: a run left another table");
    }
}

#[test]
fn a_purge_or_a_closed_row_is_not_part_of_a_run() {
    let (hub, peers) = linked();
    let peer = &peers[0];
    let purge = PeerNotice::SessionChanged {
        session: std::sync::Arc::new(json!({"sessionId": "s1"})),
        kind: "purged".into(),
        seq: 0,
    };
    assert!(hub.batchable_change(&peer.name, &purge).is_none());
    let mut closed = row(2, 5);
    closed["status"] = json!("closed");
    hub.apply_peer_notice(
        &peer.name,
        peer.generation,
        PeerNotice::SessionChanged {
            session: std::sync::Arc::new(closed),
            kind: "status".into(),
            seq: 0,
        },
    );
    let again = PeerNotice::SessionChanged {
        session: std::sync::Arc::new(row(2, 6)),
        kind: "status".into(),
        seq: 0,
    };
    assert!(hub.batchable_change(&peer.name, &again).is_none(), "a closed row's change");
    let live = PeerNotice::SessionChanged {
        session: std::sync::Arc::new(row(3, 6)),
        kind: "status".into(),
        seq: 0,
    };
    assert_eq!(hub.batchable_change(&peer.name, &live), Some("s3"));
}

#[test]
fn a_run_skips_a_peer_instance_that_is_gone() {
    let (hub, peers) = linked();
    let notices = vec![
        (
            peers[0].name.clone(),
            peers[0].generation + 1,
            PeerNotice::SessionChanged {
                session: std::sync::Arc::new(row(1, 9)),
                kind: "status".into(),
                seq: 0,
            },
        ),
        (
            peers[1].name.clone(),
            peers[1].generation,
            PeerNotice::SessionChanged {
                session: std::sync::Arc::new(row(1, 9)),
                kind: "status".into(),
                seq: 0,
            },
        ),
    ];
    let applied = hub.apply_session_changes(notices);
    assert_eq!(applied.len(), 1);
    assert_eq!(applied[0].peer(), peers[1].name);
    let rows = hub.remote_sessions.read();
    assert_eq!(rows.find_mux(&peers[0].name, "s1").unwrap().1.summary.updated_ms(), 1);
    assert_eq!(rows.find_mux(&peers[1].name, "s1").unwrap().1.summary.updated_ms(), 9);
}

fn changed(session: Value, kind: &str, seq: u64) -> PeerNotice {
    PeerNotice::SessionChanged { session: std::sync::Arc::new(session), kind: kind.into(), seq }
}

/// A turn's changes of one session as they come in a round: whole rows, the last the turn's end.
fn turn(peer: &Arc<Peer>, session: usize, from: u64) -> Vec<(String, u64, PeerNotice)> {
    ["status", "turn_started", "user_message", "turn_result", "turn_end", "status"]
        .iter()
        .enumerate()
        .map(|(i, kind)| {
            let at = from + i as u64;
            (peer.name.clone(), peer.generation, changed(row(session, at as usize), kind, at))
        })
        .collect()
}

#[test]
fn a_sessions_changes_in_one_run_are_one_row_built_and_each_still_announced() {
    let (alone, alone_peers) = linked();
    let (runs, run_peers) = linked();
    // Two sessions' turns interleaved, as a round's notices queue behind each other.
    let interleave = |peers: &[Arc<Peer>]| {
        let (a, b) = (turn(&peers[0], 1, 10), turn(&peers[1], 2, 20));
        a.into_iter().zip(b).flat_map(|(x, y)| [x, y]).collect::<Vec<_>>()
    };
    for (peer, generation, notice) in interleave(&alone_peers) {
        alone.apply_peer_notice(&peer, generation, notice);
    }
    let mut heard = runs.events.subscribe();
    let applied = runs.apply_session_changes(interleave(&run_peers));
    assert_eq!(applied.len(), 2, "one row built and put in the table per session");
    for change in applied {
        runs.session_change_announce(change);
    }
    assert_eq!(table(&alone), table(&runs), "folding left another table");
    let mut told: BTreeMap<String, Vec<(String, u64, u64)>> = BTreeMap::new();
    while let Ok(ev) = heard.try_recv() {
        let Some(remote) = ev.remote.as_ref() else { continue };
        told.entry(remote.peer.clone()).or_default().push((
            ev.record.kind.clone(),
            ev.record.seq,
            remote.summary.updated_ms(),
        ));
    }
    for (peer, from) in [(&run_peers[0].name, 10), (&run_peers[1].name, 20)] {
        let kinds = &told[peer];
        let expected: Vec<_> = turn(&run_peers[0], 0, from)
            .into_iter()
            .map(|(_, _, n)| match n {
                PeerNotice::SessionChanged { kind, seq, .. } => (kind, seq, from + 5),
                _ => unreachable!(),
            })
            .collect();
        assert_eq!(kinds, &expected, "every kind, in order, with the row it led to");
    }
}

#[test]
fn an_asks_change_never_folds_into_a_later_one() {
    let (hub, peers) = linked();
    let p = &peers[0];
    let notices = vec![
        (p.name.clone(), p.generation, changed(row(4, 30), "status", 30)),
        (p.name.clone(), p.generation, changed(row(4, 31), "permission_request", 31)),
        (p.name.clone(), p.generation, changed(row(4, 32), "status", 32)),
        (p.name.clone(), p.generation, changed(row(4, 33), "turn_end", 33)),
    ];
    let mut heard = hub.events.subscribe();
    let applied = hub.apply_session_changes(notices);
    assert_eq!(applied.len(), 3, "the ask's row is its own: before it, it, after it");
    for change in applied {
        hub.session_change_announce(change);
    }
    let mut told = Vec::new();
    while let Ok(ev) = heard.try_recv() {
        if let Some(remote) = ev.remote.as_ref() {
            told.push((ev.record.kind.clone(), remote.summary.updated_ms()));
        }
    }
    assert_eq!(
        told,
        [
            ("status".to_owned(), 30),
            ("permission_request".to_owned(), 31),
            ("status".to_owned(), 33),
            ("turn_end".to_owned(), 33),
        ]
    );
    let rows = hub.remote_sessions.read();
    assert_eq!(rows.find_mux(&p.name, "s4").unwrap().1.summary.updated_ms(), 33);
}

/// Deterministic benchmark of `Hub::apply_session_changes` writer-lock hold time across 2,000
/// sessions (4 peers x 500 sessions) in `CHANGES_PER_HOLD` (256) batches.
#[test]
fn bench_apply_session_changes_2000_sessions() {
    let (hub, peers) = linked();
    let mut hold_us = Vec::new();
    for turn in [2, 10, 20] {
        let mut notices = round(&peers, turn).into_iter().peekable();
        while notices.peek().is_some() {
            let chunk: Vec<_> = notices.by_ref().take(CHANGES_PER_HOLD).collect();
            let start = std::time::Instant::now();
            let applied = hub.apply_session_changes(chunk);
            hold_us.push(start.elapsed().as_micros());
            assert!(!applied.is_empty());
        }
    }
    hold_us.sort_unstable();
    let p50 = hold_us[hold_us.len() / 2];
    let p95 = hold_us[(hold_us.len() * 95 / 100).min(hold_us.len() - 1)];
    let max = *hold_us.last().unwrap();
    let total: u128 = hold_us.iter().sum();
    eprintln!(
        "BENCH apply_session_changes sessions={} batch={} holds={} p50_ms={:.3} p95_ms={:.3} max_ms={:.3} total_ms={:.3}",
        PEERS * ROWS,
        CHANGES_PER_HOLD,
        hold_us.len(),
        p50 as f64 / 1_000.0,
        p95 as f64 / 1_000.0,
        max as f64 / 1_000.0,
        total as f64 / 1_000.0,
    );
}

#[test]
fn a_run_with_tools_and_time_breakdown_builds_nothing_under_the_writer_lock() {
    let (hub, peers) = linked();
    let peer = &peers[0];
    let big_tools: Vec<Value> = (0..120)
        .map(|i| json!({"id": format!("mcp:tool_{i}"), "description": "x".repeat(256)}))
        .collect();
    let big_chart = json!({"buckets": vec![1u64; 4096]});
    // Seed 64 rows with heavy tools + timeBreakdown payloads.
    let seeded: Vec<Value> = (0..64)
        .map(|s| {
            let mut r = row(s, 10);
            r["tools"] = Value::Array(big_tools.clone());
            r["toolsMutable"] = json!(true);
            r["timeBreakdown"] = big_chart.clone();
            r
        })
        .collect();
    hub.apply_peer_notice(&peer.name, peer.generation, PeerNotice::sessions_from_values(seeded));
    // Two non-folding changes per session (including a permission_request) so `previous != base`
    // would have triggered JSON parse + PeerRow::new under remote_sessions.write().
    let mut notices = Vec::with_capacity(128);
    for s in 0..64 {
        notices.push((peer.name.clone(), peer.generation, changed(row(s, 20), "status", 20)));
        notices.push((
            peer.name.clone(),
            peer.generation,
            changed(row(s, 21), "permission_request", 21),
        ));
    }
    under_writer::take();
    let start = std::time::Instant::now();
    let applied = hub.apply_session_changes(notices);
    let took = start.elapsed();
    let cost = under_writer::take();
    assert_eq!(applied.len(), 128);
    assert_eq!(cost.holds, 1, "one writer lock hold for the batch");
    assert_eq!(cost.built, 0, "zero PeerRow::new builds under remote_sessions.write()");
    let stored = hub.remote_sessions.read().find_mux(&peer.name, "s0").unwrap().1.summary.value();
    assert_eq!(stored["tools"].as_array().unwrap().len(), 120);
    assert_eq!(stored["toolsMutable"], true);
    assert_eq!(stored["timeBreakdown"]["buckets"].as_array().unwrap().len(), 4096);
    eprintln!(
        "BENCH apply_session_changes_heavy_rows count=128 holds={} built_under_lock={} took_ms={:.3}",
        cost.holds,
        cost.built,
        took.as_secs_f64() * 1_000.0
    );
}
