//! iPhone Use's requests to the daemon's own Computer Use worker (a Mac build with no cmux
//! Remote: the Screen Sharing helper's `__computer-use-worker`): `computer_use.iphone_mirroring`
//! and `computer_use.iphone_bluetooth`, each one control line answered by the worker.

use std::sync::atomic::Ordering;
use std::sync::mpsc::sync_channel;
use std::time::Duration;

use serde_json::{Value, json};

use super::{ComputerUseHost, Inner, lock};

/// How long an iPhone Mirroring request waits for the worker: a capture (10 s at most) or a
/// gesture with pauses; under the app's own 25 s.
pub(crate) const IPHONE_MIRRORING_WAIT: Duration = Duration::from_secs(20);
/// How long an iPhone Use Bluetooth request waits for the worker: a write is at most 15 s of
/// reports (cmux_computer_use::iphone_bluetooth::MAX_TOTAL_MS); under the app's own 25 s.
pub(crate) const IPHONE_BLUETOOTH_WAIT: Duration = Duration::from_secs(20);

impl ComputerUseHost {
    /// iPhone Use's `computer_use.iphone_mirroring` request (the cmux app's, checked by
    /// `remote-host-call`) where this daemon runs the Computer Use worker itself (a Mac build with
    /// no cmux Remote): the worker captures and drives iPhone Mirroring under the grants it holds
    /// (cmux_computer_use::iphone_mirroring). Starts the worker when none runs. `Err` is the
    /// refusal's code (`mirroring_not_running`, `permission`, ... or `unavailable`) and message.
    pub(crate) fn iphone_mirroring(
        &self,
        request: Value,
        wait: Duration,
    ) -> Result<Value, (String, String)> {
        self.iphone_request(cmux_computer_use::iphone_mirroring::CONTROL_TYPE, request, wait)
    }

    /// iPhone Use's `computer_use.iphone_bluetooth` request, as [`Self::iphone_mirroring`]: the
    /// worker is the Mac's Bluetooth keyboard and pointer under its own Bluetooth grant
    /// (cmux_computer_use::iphone_bluetooth). `Err` is the refusal's code
    /// (`bluetooth_unavailable`, `permission`, `bluetooth_not_connected`, ... or `unavailable`).
    pub(crate) fn iphone_bluetooth(
        &self,
        request: Value,
        wait: Duration,
    ) -> Result<Value, (String, String)> {
        self.iphone_request(cmux_computer_use::iphone_bluetooth::CONTROL_TYPE, request, wait)
    }

    /// One iPhone Use control line of type `kind` to the worker (started when none runs) and its
    /// answer, or the refusal's code and message.
    fn iphone_request(
        &self,
        kind: &str,
        request: Value,
        wait: Duration,
    ) -> Result<Value, (String, String)> {
        let link = Inner::ensure_link(&self.inner)
            .map_err(|reason| ("unavailable".to_string(), reason))?;
        let id = self.inner.next_request.fetch_add(1, Ordering::Relaxed) + 1;
        let line = json!({"type": kind, "id": id, "request": request});
        let (tx, rx) = sync_channel(1);
        lock(&self.inner.replies).insert(id, tx);
        if !link.send(&line) {
            lock(&self.inner.replies).remove(&id);
            return Err(("unavailable".into(), "the Computer Use worker stopped".into()));
        }
        let reply = rx.recv_timeout(wait);
        lock(&self.inner.replies).remove(&id);
        let reply = reply.map_err(|_| {
            ("unavailable".to_string(), "the Computer Use worker did not answer".to_string())
        })?;
        if let Some(error) = reply.get("error") {
            let field = |key: &str, default: &str| {
                error.get(key).and_then(Value::as_str).unwrap_or(default).to_string()
            };
            return Err((field("code", "failed"), field("message", "refused")));
        }
        Ok(reply.get("result").cloned().unwrap_or_else(|| json!({})))
    }
}
