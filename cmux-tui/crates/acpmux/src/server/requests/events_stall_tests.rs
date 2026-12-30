//! Regression test for the live Tokio runtime wedge (`status=72`): when Tokio's bounded
//! blocking pool is saturated, concurrent `_acpmux/events` and `_acpmux/attach` reads must wait
//! asynchronously in the blocking queue instead of detaching worker cores via `block_in_place`.

use super::*;
use crate::hub::Hub;
use serde_json::json;
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

#[test]
fn events_and_attach_do_not_wedge_runtime_when_blocking_pool_is_saturated() {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(4)
        .enable_all()
        .build()
        .unwrap();

    rt.block_on(async {
        let dir = tempfile::tempdir().unwrap();
        let fake = crate::manifest_path("/tests/fake_agent.py");
        let mut cfg: crate::config::Config = serde_json::from_value(json!({
            "harnesses": {"fake": {"argv": ["python3", fake]}},
            "defaultHarness": "fake",
        }))
        .unwrap();
        cfg.store.mode = crate::config::StoreMode::Local;
        let store = crate::store::open(&cfg.store, dir.path()).unwrap();
        let hub = Hub::new(cfg, store);
        let session = hub
            .new_session(crate::hub::NewRequest {
                harness: Some("fake".into()),
                name: Some("stall-check".into()),
                cwd: Some(dir.path().to_path_buf()),
                ..crate::hub::NewRequest::default()
            })
            .await
            .unwrap();
        hub.append_quiet(&session, "agent", "agent_message_chunk", json!({"text": "hi"}));
        let sid = session.id.clone();

        // Saturate all 4 blocking threads with parked work (mirroring startup log loads +
        // cloud fetches saturating a bounded blocking pool).
        let (started_tx, started_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let mut blockers = Vec::new();
        for _ in 0..4 {
            let started_tx = started_tx.clone();
            let release_rx = Arc::clone(&release_rx);
            blockers.push(tokio::task::spawn_blocking(move || {
                let _ = started_tx.send(());
                let _ = release_rx.lock().unwrap().recv_timeout(Duration::from_secs(10));
            }));
        }
        for _ in 0..4 {
            started_rx.recv_timeout(Duration::from_secs(5)).expect("blocking pool thread started");
        }

        // Launch more concurrent `_acpmux/events` and attach-page reads than `worker_threads +
        // max_blocking_threads` (6 > 2 + 4). With `block_in_place`, both worker cores would be
        // detached into the full blocking queue and freeze the runtime completely.
        let mut reads = Vec::new();
        for i in 0..3 {
            let hub = Arc::clone(&hub);
            let params = json!({"sessionId": sid, "limit": 10 + i});
            reads.push(tokio::spawn(async move {
                let reply = dispatch(&hub, method::MUX_EVENTS, &params, None).await.unwrap();
                assert!(reply["events"].is_array());
            }));
        }
        for _ in 0..3 {
            let hub = Arc::clone(&hub);
            let sid = sid.clone();
            reads.push(tokio::spawn(async move {
                let (page, _) = super::super::settled_attach::read_attach_page(
                    &hub,
                    sid,
                    0,
                    None,
                    10,
                    None,
                    true,
                    crate::hub::EventFilter::default(),
                    true,
                )
                .await
                .unwrap();
                assert!(!page.events.is_empty());
            }));
        }

        // Give the 6 read tasks a moment to enter `spawn_blocking` and queue up.
        tokio::time::sleep(Duration::from_millis(50)).await;

        // Async worker threads must remain completely free and responsive.
        let probe_start = Instant::now();
        tokio::time::timeout(Duration::from_millis(500), tokio::spawn(async {}))
            .await
            .expect("runtime workers wedged while blocking pool was saturated")
            .unwrap();
        assert!(
            probe_start.elapsed() < Duration::from_millis(250),
            "probe task waited {:?}",
            probe_start.elapsed()
        );

        // Unblock the pool and verify every queued read completes cleanly.
        drop(release_tx);
        for b in blockers {
            b.await.unwrap();
        }
        for r in reads {
            tokio::time::timeout(Duration::from_secs(5), r)
                .await
                .expect("queued read timed out after pool freed")
                .unwrap();
        }
    });
}
