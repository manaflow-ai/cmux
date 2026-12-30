//! Part of `Hub`: writes `crate::turns_file` (`$ACPMUX_HOME/turns.json`) from the live
//! sessions' turns, the count `daemon status` reports as `host_pressure.local_turns`
//! (`hub/views/host_load.rs`), so `acpmux host load` reads it without asking this daemon.
// Only a Linux daemon writes it (`daemon.rs`).
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::hub::*;

/// Poll interval while startup is settling; once settled and idle (`local_turns == 0`), we keep
/// `turns.json` fresh every 10 s (< `turns_file::FRESH` 15 s) while cutting idle wakes 60->6/min.
const STARTUP_SETTLE_POLL: std::time::Duration = std::time::Duration::from_secs(1);
const IDLE_HEARTBEAT: std::time::Duration = std::time::Duration::from_secs(10);

fn heartbeat_for(local_turns: u64, settled: bool) -> std::time::Duration {
    if local_turns > 0 {
        crate::turns_file::HEARTBEAT
    } else if !settled {
        STARTUP_SETTLE_POLL
    } else {
        IDLE_HEARTBEAT
    }
}

async fn drive_turns_file<E: Clone>(
    mut events: tokio::sync::broadcast::Receiver<E>,
    mut is_local_mux: impl FnMut(&E) -> bool,
    mut sample: impl FnMut() -> Option<(u64, bool, u64)>,
    mut write_fn: impl FnMut(u64, u64),
) {
    let Some((initial, settled, now_ms)) = sample() else { return };
    write_fn(initial, now_ms);
    let mut last = (initial, now_ms);
    let mut next_deadline = tokio::time::Instant::now() + heartbeat_for(initial, settled);

    loop {
        let timer_fired = tokio::select! {
            ev = events.recv() => match ev {
                Ok(ev) if !is_local_mux(&ev) => continue,
                Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => false,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
            },
            _ = tokio::time::sleep_until(next_deadline) => true,
        };
        let Some((n, settled, now_ms)) = sample() else { return };
        let cadence = heartbeat_for(n, settled);
        let changed = last.0 != n;
        // Trust monotonic `timer_fired` so wall-clock truncation or NTP slew never skips a write.
        let heartbeat_due =
            timer_fired || now_ms.saturating_sub(last.1) >= cadence.as_millis() as u64;
        if changed || heartbeat_due {
            write_fn(n, now_ms);
            last = (n, now_ms);
        }
        if timer_fired || changed || heartbeat_due {
            next_deadline = tokio::time::Instant::now() + cadence;
        }
    }
}

impl Hub {
    /// The live sessions running a turn now; no metadata read, no sort.
    pub(crate) fn local_turn_count(&self) -> u64 {
        self.live_session_handles()
            .iter()
            .filter(|s| s.turn.lock().unwrap_or_else(|e| e.into_inner()).is_some())
            .count() as u64
    }

    /// Writes the count immediately on local turn transitions and keeps `turns.json` fresh every
    /// `HEARTBEAT` (5 s) while turns run or `IDLE_HEARTBEAT` (10 s, < `FRESH` 15 s) while idle.
    pub(crate) fn start_turns_file(self: &Arc<Self>) {
        // Every local `dir == "mux"` record rides `ControlBus`; using it avoids pinning the raw
        // 8,192-slot `Events.tx` ring and avoids waking `turns-file` on streaming token chunks.
        let events = self.subscribe_control();
        let hub = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("turns-file", async move {
            drive_turns_file(
                events,
                |ev: &HubEvent| ev.remote.is_none() && ev.record.dir == "mux",
                move || {
                    hub.upgrade().map(|h| {
                        (h.local_turn_count(), h.startup_settled(), crate::store::now_ms())
                    })
                },
                |n, now| {
                    crate::turns_file::write_later(
                        crate::turns_file::path(),
                        crate::turns_file::encode(n, now),
                    );
                },
            )
            .await;
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::Duration;

    #[tokio::test(start_paused = true)]
    async fn event_driven_transitions_and_fresh_idle_heartbeat() {
        assert!(IDLE_HEARTBEAT < crate::turns_file::FRESH);
        let (tx, rx) = tokio::sync::broadcast::channel::<(&'static str, bool)>(16);
        let count = Arc::new(AtomicU64::new(0));
        let clock = Arc::new(AtomicU64::new(10_000));
        let writes: Arc<Mutex<Vec<(u64, u64)>>> = Arc::new(Mutex::new(Vec::new()));
        let (c, cl, w) = (count.clone(), clock.clone(), writes.clone());
        let task = tokio::spawn(drive_turns_file(
            rx,
            |ev| !ev.1 && ev.0 == "mux",
            move || Some((c.load(Ordering::SeqCst), true, cl.load(Ordering::SeqCst))),
            move |n, at| w.lock().unwrap().push((n, at)),
        ));

        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![(0, 10_000)]);

        tx.send(("in", false)).unwrap();
        tx.send(("mux", true)).unwrap();
        tokio::time::advance(Duration::from_secs(9)).await;
        tokio::task::yield_now().await;
        assert_eq!(writes.lock().unwrap().len(), 1);

        // At 10s (IDLE_HEARTBEAT): writes even without wall-clock advance (monotonic skew guard).
        tokio::time::advance(Duration::from_secs(1)).await;
        tokio::task::yield_now().await;
        assert_eq!(writes.lock().unwrap().len(), 2);

        count.store(1, Ordering::SeqCst);
        clock.store(22_000, Ordering::SeqCst);
        tx.send(("mux", false)).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(writes.lock().unwrap().last().copied(), Some((1, 22_000)));

        clock.store(27_000, Ordering::SeqCst);
        tokio::time::advance(crate::turns_file::HEARTBEAT).await;
        tokio::task::yield_now().await;
        assert_eq!(writes.lock().unwrap().last().copied(), Some((1, 27_000)));

        drop(tx);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn control_bus_drives_turns_file_without_raw_events_receiver() {
        let cfg: Config = serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
        let hub = Hub::new(
            cfg.clone(),
            crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap(),
        );
        hub.insert_test_session(
            serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": "s-turns",
                "name": "s-turns", "harness": "claude", "family": "claude",
                "cwd": "/w", "status": "running", "createdAt": 1, "updatedAt": 1,
            }))
            .unwrap(),
        );
        let session = hub.resolve("s-turns").unwrap();
        let events = hub.subscribe_control();
        assert_eq!(
            hub.events.raw_receiver_count(),
            0,
            "turns-file subscription must not pin raw Events.tx"
        );
        let count = Arc::new(AtomicU64::new(0));
        let writes: Arc<Mutex<Vec<u64>>> = Arc::new(Mutex::new(Vec::new()));
        let (c, w) = (count.clone(), writes.clone());
        let task = tokio::spawn(drive_turns_file(
            events,
            |ev: &HubEvent| ev.remote.is_none() && ev.record.dir == "mux",
            move || Some((c.load(Ordering::SeqCst), true, 10_000)),
            move |n, _| w.lock().unwrap().push(n),
        ));
        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![0]);

        // Streaming chunks never reach ControlBus or wake turns-file.
        for _ in 0..64 {
            hub.append(&session, "in", "agent_message_chunk", json!({"text": "x"}));
        }
        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![0]);

        // Local mux turn transition wakes turns-file immediately.
        count.store(1, Ordering::SeqCst);
        hub.append(&session, "mux", "turn_started", json!({"turnId": "t-1"}));
        tokio::time::timeout(Duration::from_secs(2), async {
            while writes.lock().unwrap().last().copied() != Some(1) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("turns-file should observe local mux transition via ControlBus");

        task.abort();
        let _ = task.await;
    }
}
