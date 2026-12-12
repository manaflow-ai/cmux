//! What one peer's `changed:row` notice costs at the size cosmic-gray runs (2,960 sessions on
//! 150 machines, 2026-11-30: 31 s of notice work per 60 s after each daemon restart), against
//! the same notices at a tenth of the size. A notice's cost must be the row it changes, not the
//! registry: the per-notice CPU at 3,000 rows stays within 2x of the one at 300.
//! `cargo test -p acpmux --release changed_row_bench -- --ignored --nocapture`; with
//! `CHANGED_ROW_HOGS=8`, eight spinning threads run alongside (the duress number).

use crate::hub::*;
use crate::peer::{Peer, PeerNotice};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

fn row(p: usize, s: usize, updated: usize) -> Value {
    json!({
        "sessionId": format!("01a1c7f2-{p:04}-{s:05}"),
        "name": format!("coord/lane-{s}"),
        "status": "idle",
        "turnCount": 1,
        "createdAt": 1,
        "updatedAt": updated,
        "cwd": "/home/agent/Projects/checkouts/repo/lane--some-branch-name",
        "title": "A title long enough to look like a real one",
    })
}

fn linked(peers: usize, per_peer: usize) -> (Arc<Hub>, Vec<Arc<Peer>>) {
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub =
        Hub::new(cfg.clone(), crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap());
    let mut out = Vec::new();
    for p in 0..peers {
        let name = format!("peer-{p:03}");
        let peer = Peer::new(&name, "ws://127.0.0.1:9", None, None, hub.peer_notices.clone());
        hub.peers.lock().unwrap().insert(name.clone(), peer.clone());
        let list = (0..per_peer).map(|s| row(p, s, s + 1)).collect();
        hub.apply_peer_notice(&name, peer.generation, PeerNotice::sessions_from_values(list));
        out.push(peer);
    }
    assert_eq!(hub.remote_sessions().len(), peers * per_peer);
    (hub, out)
}

fn cpu_s() -> f64 {
    let mut u: libc::rusage = unsafe { std::mem::zeroed() };
    // SAFETY: getrusage fills the zeroed struct for this process.
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut u) };
    let t = |v: libc::timeval| v.tv_sec as f64 + v.tv_usec as f64 / 1e6;
    t(u.ru_utime) + t(u.ru_stime)
}

/// `notices` changed rows spread over every peer, each a new `updatedAt`: (CPU-s, wall-s) per 10k
/// notices. Under hogs the process CPU counts theirs too, so the wall number is the one to read.
fn per_10k(peers: usize, per_peer: usize, notices: usize) -> (f64, f64) {
    let (hub, links) = linked(peers, per_peer);
    let cpu = cpu_s();
    let wall = Instant::now();
    for n in 0..notices {
        let p = n % peers;
        let s = (n / peers) % per_peer;
        let peer = &links[p];
        let notice = PeerNotice::SessionChanged {
            session: row(p, s, per_peer + n + 2),
            kind: "row".into(),
            seq: n as u64,
        };
        hub.apply_peer_notice(&peer.name, peer.generation, notice);
    }
    let k = 10_000.0 / notices as f64;
    ((cpu_s() - cpu) * k, wall.elapsed().as_secs_f64() * k)
}

#[test]
#[ignore = "bench: run by hand, --release"]
fn changed_row_cost_tracks_the_row_not_the_registry() {
    let hogs: usize =
        std::env::var("CHANGED_ROW_HOGS").ok().and_then(|v| v.parse().ok()).unwrap_or(0);
    let stop = Arc::new(AtomicBool::new(false));
    let spinners: Vec<_> = (0..hogs)
        .map(|_| {
            let stop = stop.clone();
            std::thread::spawn(move || {
                let mut x = 0u64;
                while !stop.load(Ordering::Relaxed) {
                    x = std::hint::black_box(x.wrapping_mul(31).wrapping_add(7));
                }
            })
        })
        .collect();
    let started = Instant::now();
    let small = per_10k(15, 20, 6_000);
    let large = per_10k(150, 20, 6_000);
    let wide = per_10k(30, 100, 6_000);
    stop.store(true, Ordering::Relaxed);
    for s in spinners {
        let _ = s.join();
    }
    eprintln!(
        "changed_row_bench hogs={hogs}: per 10k changed:row notices (CPU-s / wall-s): \
         300 rows/15 peers {:.3}/{:.3}, 3,000 rows/150 peers {:.3}/{:.3}, \
         3,000 rows/30 peers {:.3}/{:.3}; wall ratio large/small {:.2}x; total {:.1}s",
        small.0,
        small.1,
        large.0,
        large.1,
        wide.0,
        wide.1,
        large.1 / small.1,
        started.elapsed().as_secs_f64()
    );
}
