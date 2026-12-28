//! Connection RPC transport, config/record persistence, and helper utilities
//! for `remote_host/unix.rs`.

use std::io::Write;
use std::path::Path;
use std::sync::mpsc::{Receiver, SyncSender};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use serde_json::{Value, json};

use super::{CALL_TIMEOUT, Connection, HostRecord, RemoteConfig};
#[cfg(target_os = "macos")]
use super::platform;

impl Connection {
    /// Whether the host reports a running Screen Sharing session.
    pub(super) fn busy(&self) -> bool {
        lock(&self.status).get("busy").and_then(Value::as_bool).unwrap_or(false)
    }

    /// One request whose answer nobody waits for.
    pub(super) fn notify(&self, method: &str) {
        let id = self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let _ =
            writeln!(lock(&self.writer), "{}", json!({"id": id, "method": method, "params": {}}));
    }

    /// Waits until the host's connection ended, at most `limit`; whether it did.
    pub(super) fn wait_closed(&self, limit: Duration) -> bool {
        let guard = lock(&self.closed.0);
        let (guard, _) = self
            .closed
            .1
            .wait_timeout_while(guard, limit, |closed| !*closed)
            .unwrap_or_else(PoisonError::into_inner);
        *guard
    }

    pub(super) fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        self.call_with_timeout(method, params, CALL_TIMEOUT)
    }

    pub(super) fn call_with_timeout(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (sender, receiver): (SyncSender<Value>, Receiver<Value>) =
            std::sync::mpsc::sync_channel(1);
        lock(&self.pending).insert(id, sender);
        let request = json!({"id": id, "method": method, "params": params});
        if writeln!(lock(&self.writer), "{request}").is_err() {
            lock(&self.pending).remove(&id);
            return Err("cmux Remote stopped".into());
        }
        let answer = receiver.recv_timeout(timeout).map_err(|_| {
            lock(&self.pending).remove(&id);
            format!("cmux Remote did not answer {method}")
        })?;
        if answer.get("ok").and_then(Value::as_bool) == Some(true) {
            return Ok(answer.get("result").cloned().unwrap_or(Value::Null));
        }
        let code = answer.pointer("/error/code").and_then(Value::as_str).unwrap_or("failed");
        let message = answer
            .pointer("/error/message")
            .and_then(Value::as_str)
            .unwrap_or("cmux Remote refused");
        Err(format!("{code}: {message}"))
    }
}

pub(super) fn stream_timeout(stream: &std::os::unix::net::UnixStream, timeout: Option<Duration>) {
    let _ = stream.set_read_timeout(timeout);
}

pub(super) fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(super) fn mint_secret() -> Result<String, String> {
    let mut bytes = [0_u8; 32];
    getrandom::fill(&mut bytes).map_err(|error| format!("cannot mint a secret: {error}"))?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// The saved switches. No file is the defaults (nothing on until the app sends its
/// switches); a file that cannot be read or parsed is said in the log, never
/// turned into everything off with nothing shown.
pub(super) fn read_config(path: &Path) -> RemoteConfig {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|error| {
            eprintln!(
                "cmux-tui: cmux Remote: {} is not valid ({error}); nothing on until the app sends its switches",
                path.display()
            );
            RemoteConfig::default()
        }),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => RemoteConfig::default(),
        Err(error) => {
            eprintln!(
                "cmux-tui: cmux Remote: cannot read {} ({error}); nothing on until the app sends its switches",
                path.display()
            );
            RemoteConfig::default()
        }
    }
}

pub(super) fn write_config(path: &Path, config: &RemoteConfig) {
    if let Ok(bytes) = serde_json::to_vec_pretty(config) {
        write_private(path, &bytes);
    }
}

pub(super) fn read_record(path: &Path) -> Option<HostRecord> {
    std::fs::read(path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())
}

pub(super) fn write_record(path: &Path, record: &HostRecord) {
    if let Ok(bytes) = serde_json::to_vec(record) {
        write_private(path, &bytes);
    }
}

/// Writes `bytes` to `path` atomically, mode 0600, in a 0700 directory.
pub(super) fn write_private(path: &Path, bytes: &[u8]) {
    let _ = write_private_checked(path, bytes);
}

/// [`write_private`], saying whether the file is in place.
pub(super) fn write_private_checked(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    let dir = path.parent().ok_or_else(|| std::io::Error::other("no folder"))?;
    std::fs::create_dir_all(dir)?;
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    let temporary = path.with_extension("tmp");
    let _ = std::fs::remove_file(&temporary);
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)
        .and_then(|mut file| file.write_all(bytes))?;
    std::fs::rename(&temporary, path)
}

/// Why a request found nothing turned on (Computer Use off, and signed out of Screen Sharing).
/// Callers read "is off" in it as the off state.
pub(super) const OFF: &str = "Computer Use is off. Turn it on in Settings > Computer Use.";

/// Whether this cmux build embeds cmux Remote (`CMUX_REMOTE_APP`, or the app
/// bundle that holds this daemon). Never starts or stages it.
pub fn bundled() -> bool {
    #[cfg(target_os = "macos")]
    {
        platform::embedded().is_ok()
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

/// A live process's start time (macOS), for the app grant.
#[cfg(target_os = "macos")]
pub fn process_stamp(pid: u32) -> Option<(u64, u64)> {
    platform::process_start(pid)
}
