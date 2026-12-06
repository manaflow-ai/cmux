//! What the daemon's slow handlers compute per call at fleet scale (a census of lane host 45:
//! `_acpmux/peers`, `_acpmux/sync/pull`, `_acpmux/host_health` held tokio workers for seconds):
//! one peer per machine of the real fleet registry, about 11k mirrored sessions, and a synced
//! replica of 11k keys. Same harness before and after a change; prints per-call ms.
//! `FLEET_REGISTRY=~/Projects/leo-workspace/machines/fleet-registry.json \
//!  cargo test -p acpmux --release --lib handlers_cost -- --ignored --nocapture --test-threads=1`

use super::*;
use crate::peer::{Peer, PeerNotice};
use std::time::Instant;

const ROWS: usize = 11_000;
const RUNS: u32 = 20;

fn registry_names() -> Vec<String> {
    let path = std::env::var("FLEET_REGISTRY").expect("FLEET_REGISTRY names the registry file");
    let reg: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    reg["machines"].as_object().unwrap().keys().cloned().collect()
}

fn ms(f: impl Fn()) -> f64 {
    f();
    let t = Instant::now();
    for _ in 0..RUNS {
        f();
    }
    t.elapsed().as_secs_f64() * 1000.0 / f64::from(RUNS)
}

#[test]
#[ignore = "manual fleet-scale handler cost"]
fn handlers_cost() {
    let names = registry_names();
    let mut config = Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let per_peer = ROWS / names.len();
    for name in &names {
        let (tx, _rx) = tokio::sync::mpsc::channel(8);
        let peer = Peer::new(name, &format!("ssh://{name}"), None, None, tx);
        hub.peers.lock().unwrap().insert(name.clone(), peer.clone());
        let rows = (0..per_peer)
            .map(|s| {
                json!({"sessionId": format!("{name}-{s:05}"), "name": format!("lane-{s}"),
                       "status": "idle", "turnCount": 1, "createdAt": 1, "updatedAt": s + 1})
            })
            .collect();
        hub.apply_peer_notice(name, peer.generation, PeerNotice::sessions_from_values(rows));
    }
    for k in 0..ROWS {
        hub.synced_record(format!("name:chat-{k:05}"), json!(format!("lane {k}")));
    }
    let peers = ms(|| {
        std::hint::black_box(hub.peers());
    });
    let pull = ms(|| {
        std::hint::black_box(hub.sync_pull(&json!({"vv": {}})).unwrap());
    });
    let pull_current = ms(|| {
        let vv = serde_json::to_value(hub.synced().vv()).unwrap();
        std::hint::black_box(hub.sync_pull(&json!({"vv": vv})).unwrap());
    });
    eprintln!(
        "HANDLERS-COST peers={} rows={} peers_ms={peers:.2} sync_pull_full_ms={pull:.2} sync_pull_current_ms={pull_current:.2}",
        names.len(),
        hub.remote_sessions.read().len()
    );
}
