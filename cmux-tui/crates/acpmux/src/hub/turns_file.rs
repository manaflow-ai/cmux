//! Part of `Hub`: writes `crate::turns_file` (`$ACPMUX_HOME/turns.json`) from the live
//! sessions' turns, the count `daemon status` reports as `host_pressure.local_turns`
//! (`hub/views/host_load.rs`), so `acpmux host load` reads it without asking this daemon.
// Only a Linux daemon writes it (`daemon.rs`).
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::hub::*;

/// Poll interval used only while daemon startup has not settled yet (adoption may install a live
/// turn without emitting a `mux` broadcast event). Once settled and idle (`local_turns == 0`), the
/// task parks indefinitely with zero timers.
const STARTUP_SETTLE_POLL: std::time::Duration = std::time::Duration::from_secs(1);

/// Next timer deadline for the turns-file writer:
/// - `HEARTBEAT` while any local turn is running (`n > 0`),
/// - `STARTUP_SETTLE_POLL` while daemon startup is still settling,
/// - `None` when settled and idle (`n == 0`), parking indefinitely with zero wakeups.
fn next_turns_file_deadline(
    local_turns: u64,
    settled: bool,
    now: tokio::time::Instant,
) -> Option<tokio::time::Instant> {
    if local_turns > 0 {
        Some(now + crate::turns_file::HEARTBEAT)
    } else if !settled {
        Some(now + STARTUP_SETTLE_POLL)
    } else {
        None
    }
}

async fn drive_turns_file<E, F, C, S, N, W>(
    mut events: tokio::sync::broadcast::Receiver<E>,
    mut is_local_mux: F,
    mut count_fn: C,
    mut settled_fn: S,
    mut now_ms_fn: N,
    mut write_fn: W,
) where
    E: Clone,
    F: FnMut(&E) -> bool,
    C: FnMut() -> Option<u64>,
    S: FnMut() -> bool,
    N: FnMut() -> u64,
    W: FnMut(u64, u64),
{
    let heartbeat_ms = crate::turns_file::HEARTBEAT.as_millis() as u64;

    let Some(initial) = count_fn() else { return };
    let now_ms = now_ms_fn();
    write_fn(initial, now_ms);
    let mut last = (initial, now_ms);
    let mut next_deadline =
        next_turns_file_deadline(initial, settled_fn(), tokio::time::Instant::now());

    loop {
        let timer_fired = tokio::select! {
            ev = events.recv() => match ev {
                Ok(ev) => {
                    if !is_local_mux(&ev) {
                        continue;
                    }
                    false
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => false,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
            },
            _ = async {
                if let Some(deadline) = next_deadline {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => true,
        };
        let Some(n) = count_fn() else { return };
        let settled = settled_fn();
        let now_ms = now_ms_fn();
        let changed = last.0 != n;
        let heartbeat_due = n > 0 && now_ms.saturating_sub(last.1) >= heartbeat_ms;
        if changed || heartbeat_due {
            write_fn(n, now_ms);
            last = (n, now_ms);
        }
        let now_inst = tokio::time::Instant::now();
        if n == 0 && settled {
            next_deadline = None;
        } else if timer_fired || changed || heartbeat_due || next_deadline.is_none() {
            next_deadline = next_turns_file_deadline(n, settled, now_inst);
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

    /// Writes the count when it changes and every `turns_file::HEARTBEAT` while turns are active,
    /// parking with zero timers when `local_turns == 0` and startup has settled.
    pub(crate) fn start_turns_file(self: &Arc<Self>) {
        let events = self.subscribe();
        let hub = Arc::downgrade(self);
        let hub_settled = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("turns-file", async move {
            drive_turns_file(
                events,
                |ev: &HubEvent| ev.remote.is_none() && ev.record.dir == "mux",
                move || hub.upgrade().map(|h| h.local_turn_count()),
                move || hub_settled.upgrade().is_none_or(|h| h.startup_settled()),
                crate::store::now_ms,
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::time::Duration;

    #[derive(Clone, Debug)]
    struct TestEv {
        dir: &'static str,
        remote: bool,
    }

    #[tokio::test(start_paused = true)]
    async fn idle_parks_with_zero_wakeups_and_wakes_immediately_on_turn_transitions() {
        let (tx, rx) = tokio::sync::broadcast::channel::<TestEv>(16);
        let count = Arc::new(AtomicU64::new(0));
        let settled = Arc::new(AtomicBool::new(true));
        let reads = Arc::new(AtomicU64::new(0));
        let clock_ms = Arc::new(AtomicU64::new(10_000));
        let writes: Arc<Mutex<Vec<(u64, u64)>>> = Arc::new(Mutex::new(Vec::new()));

        let count_c = count.clone();
        let reads_c = reads.clone();
        let settled_c = settled.clone();
        let clock_c = clock_ms.clone();
        let writes_c = writes.clone();
        let task = tokio::spawn(drive_turns_file(
            rx,
            |ev: &TestEv| !ev.remote && ev.dir == "mux",
            move || {
                reads_c.fetch_add(1, Ordering::SeqCst);
                Some(count_c.load(Ordering::SeqCst))
            },
            move || settled_c.load(Ordering::SeqCst),
            move || clock_c.load(Ordering::SeqCst),
            move |n, at| writes_c.lock().unwrap().push((n, at)),
        ));

        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![(0, 10_000)]);
        assert_eq!(reads.load(Ordering::SeqCst), 1);

        // Idle for 10 minutes: zero timer wakeups, zero reads, zero writes.
        tokio::time::advance(Duration::from_secs(600)).await;
        tokio::task::yield_now().await;
        assert_eq!(reads.load(Ordering::SeqCst), 1);
        assert_eq!(writes.lock().unwrap().len(), 1);

        // Stream chunks and remote events do not wake the turns-file reader.
        tx.send(TestEv { dir: "in", remote: false }).unwrap();
        tx.send(TestEv { dir: "mux", remote: true }).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(reads.load(Ordering::SeqCst), 1);

        // A local turn starts: wakes immediately, writes 1, arms 5s heartbeat.
        count.store(1, Ordering::SeqCst);
        clock_ms.store(20_000, Ordering::SeqCst);
        tx.send(TestEv { dir: "mux", remote: false }).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![(0, 10_000), (1, 20_000)]);

        // Advancing by HEARTBEAT (5s) refreshes the file while local_turns > 0.
        clock_ms.store(25_000, Ordering::SeqCst);
        tokio::time::advance(crate::turns_file::HEARTBEAT).await;
        tokio::task::yield_now().await;
        assert_eq!(*writes.lock().unwrap(), vec![(0, 10_000), (1, 20_000), (1, 25_000)]);

        // Turn ends: wakes immediately, writes 0, disarms timer.
        count.store(0, Ordering::SeqCst);
        clock_ms.store(27_000, Ordering::SeqCst);
        tx.send(TestEv { dir: "mux", remote: false }).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(
            *writes.lock().unwrap(),
            vec![(0, 10_000), (1, 20_000), (1, 25_000), (0, 27_000)]
        );
        let reads_after_idle = reads.load(Ordering::SeqCst);

        // Idle for another 10 minutes: zero wakeups!
        tokio::time::advance(Duration::from_secs(600)).await;
        tokio::task::yield_now().await;
        assert_eq!(reads.load(Ordering::SeqCst), reads_after_idle);
        assert_eq!(writes.lock().unwrap().len(), 4);

        drop(tx);
        task.await.unwrap();
    }
}
