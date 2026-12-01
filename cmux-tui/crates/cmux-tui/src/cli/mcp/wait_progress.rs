//! Progress for a tool call that waits: a client that sends a `progressToken` gets
//! `notifications/progress` while the call waits (`terminal_wait`, `terminal_send`).

use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::watch;

#[cfg(not(test))]
const PROGRESS_EVERY: Duration = Duration::from_secs(5);
#[cfg(test)]
const PROGRESS_EVERY: Duration = Duration::from_millis(250);

/// Where and under which token a call reports progress.
pub(in crate::cli) struct Progress {
    output: watch::Output,
    token: Value,
}

impl Progress {
    /// The call's `_meta.progressToken`, when it sent one and the server
    /// can write notifications.
    pub(super) fn requested(params: &Value, output: Option<&watch::Output>) -> Option<Self> {
        let token = params.get("_meta")?.get("progressToken")?;
        if !(token.is_string() || token.is_i64() || token.is_u64()) {
            return None;
        }
        Some(Self { output: output?.clone(), token: token.clone() })
    }
}

/// Sends `notifications/progress` every [`PROGRESS_EVERY`] until dropped:
/// `progress` is the seconds waited, `total` the timeout.
pub(super) struct Ticker {
    stop: Option<mpsc::Sender<()>>,
    thread: Option<JoinHandle<()>>,
}

impl Ticker {
    pub(super) fn start(progress: Option<Progress>, total: Duration) -> Self {
        let Some(progress) = progress else { return Self { stop: None, thread: None } };
        let (stop, stopped) = mpsc::channel::<()>();
        let started = Instant::now();
        let spawned =
            std::thread::Builder::new().name("cmux-mcp-wait-progress".into()).spawn(move || {
                loop {
                    match stopped.recv_timeout(PROGRESS_EVERY) {
                        Err(RecvTimeoutError::Timeout) => {}
                        Ok(()) | Err(RecvTimeoutError::Disconnected) => return,
                    }
                    let elapsed = started.elapsed();
                    if elapsed >= total {
                        return;
                    }
                    let note = json!({
                        "jsonrpc": "2.0",
                        "method": "notifications/progress",
                        "params": {
                            "progressToken": progress.token.clone(),
                            "progress": (elapsed.as_millis() / 100) as f64 / 10.0,
                            "total": total.as_secs_f64(),
                        },
                    });
                    if progress.output.send(&note).is_err() {
                        return;
                    }
                }
            });
        // No thread, no notes: the wait itself still runs.
        Self { stop: Some(stop), thread: spawned.ok() }
    }
}

impl Drop for Ticker {
    fn drop(&mut self) {
        drop(self.stop.take());
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
