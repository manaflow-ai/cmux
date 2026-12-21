//! A helper app's own `cmux` process, and the daemon's record of its
//! connections.
//!
//! A helper app runs the `cmux` command line with its launch credential in
//! `CMUX_LAUNCH_CREDENTIAL` and its session's socket in `CMUX_TUI_SOCKET`.
//! That process says so on every connection it opens to the session socket,
//! before anything else: one `helper-bind` line with the credential. From
//! then on the daemon knows the connection is that helper's, so every line
//! on it (also a legacy command, which carries no credential of its own) is
//! checked against the helper's grant and recorded as the helper's
//! (`server/origin_gate/helper_control.rs`).
//!
//! The process reaches no other session: its credential means nothing
//! there, and a connection it could not bind would be the plain local
//! user's. A daemon that does not know `helper-bind` (an older build)
//! refuses the line, and the connection is not used.
//!
//! This makes the honest path do what the person allowed. It is not a
//! sandbox: a credential is attribution, and a process of the same user can
//! open the socket itself.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};

use crate::process_resources::ProcessStart;

/// The `cmd` of the line that binds a connection to a helper app.
pub const HELPER_BIND_COMMAND: &str = "helper-bind";
/// The longest reply to a bind this side reads.
const MAX_BIND_REPLY_BYTES: usize = 16 * 1024;

struct ProcessHelper {
    credential: String,
    /// The socket of the session that started the helper.
    socket: Option<PathBuf>,
}

static PROCESS_HELPER: OnceLock<ProcessHelper> = OnceLock::new();

/// Says that this process was started with `credential`, in the session
/// whose socket is `socket`. Kept only when the credential names a helper
/// app; true then. Called once, at startup.
pub fn set_process_credential(credential: &str, socket: Option<PathBuf>) -> bool {
    if !super::names_helper(credential) {
        return false;
    }
    let socket = socket.filter(|path| !path.as_os_str().is_empty());
    PROCESS_HELPER.set(ProcessHelper { credential: credential.to_string(), socket }).is_ok()
}

/// Whether this process is a helper app's.
pub fn process_is_helper() -> bool {
    PROCESS_HELPER.get().is_some()
}

fn same_socket(own: &Path, target: &Path) -> bool {
    own == target
        || matches!(
            (std::fs::canonicalize(own), std::fs::canonicalize(target)),
            (Ok(own), Ok(target)) if own == target
        )
}

/// Binds a fresh connection to the session socket `path` when this process
/// is a helper app's; nothing otherwise. An error means the connection must
/// not be used.
pub(crate) fn bind_process_connection<S: Read + Write + ?Sized>(
    stream: &mut S,
    path: &Path,
) -> std::io::Result<()> {
    let Some(helper) = PROCESS_HELPER.get() else { return Ok(()) };
    if !helper.socket.as_deref().is_some_and(|own| same_socket(own, path)) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "helper_access: a helper app's cmux reaches only the session that started it",
        ));
    }
    bind_connection(stream, &helper.credential)
}

/// Sends the bind line for `credential` on a connection nothing was sent on
/// yet, and reads its answer.
pub fn bind_connection<S: Read + Write + ?Sized>(
    stream: &mut S,
    credential: &str,
) -> std::io::Result<()> {
    let refused = |text: String| std::io::Error::new(std::io::ErrorKind::PermissionDenied, text);
    let line = serde_json::json!({
        "id": HELPER_BIND_COMMAND,
        "cmd": HELPER_BIND_COMMAND,
        "credential": credential,
    });
    let mut encoded = serde_json::to_vec(&line).map_err(std::io::Error::other)?;
    encoded.push(b'\n');
    stream.write_all(&encoded)?;
    stream.flush()?;
    // One byte at a time: nothing after the answer's line is taken from the
    // connection's next reader.
    let mut reply = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        if stream.read(&mut byte)? == 0 {
            return Err(refused("helper_access: the session closed the connection".to_string()));
        }
        let [read] = byte;
        if read == b'\n' {
            break;
        }
        reply.push(read);
        if reply.len() > MAX_BIND_REPLY_BYTES {
            return Err(refused("helper_access: the session's answer is too long".to_string()));
        }
    }
    let reply: serde_json::Value = serde_json::from_slice(&reply).map_err(std::io::Error::other)?;
    if reply.get("ok").and_then(serde_json::Value::as_bool) == Some(true)
        && reply.get("id").and_then(serde_json::Value::as_str) == Some(HELPER_BIND_COMMAND)
    {
        return Ok(());
    }
    let why = reply.get("error").and_then(serde_json::Value::as_str).unwrap_or("no reason given");
    Err(refused(format!(
        "helper_access: this session did not accept the helper app's credential ({why})"
    )))
}

/// A helper app's own process, as the cmux app named it with the grant.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct HelperProcess {
    pid: u32,
    /// When it started, read when it was named: a later process with the
    /// same id is not it.
    start: Option<ProcessStart>,
}

/// The most ancestors of a connecting process the daemon reads.
const MAX_ANCESTORS: usize = 64;
/// The most helper processes kept; the dead go first.
const MAX_HELPER_PROCESSES: usize = 1024;

/// The daemon's side: which connections are a helper app's, and which
/// processes are.
///
/// A connection is a helper's when its client bound it (`helper-bind`), or
/// when the process at its other end is the helper's process or one that
/// process started (the cmux app names the process with the grant, `pid`).
/// The second covers every `cmux` command, also one that opens its own
/// connection and sends no credential, the way a process in a cmux terminal
/// is that terminal's without its credential.
#[derive(Default)]
pub(crate) struct HelperConnections {
    /// The number of bound connections: zero skips the lock.
    count: AtomicUsize,
    bound: Mutex<HashMap<u64, String>>,
    /// The number of named processes: zero skips the lock and the reads.
    process_count: AtomicUsize,
    /// Helper key to its process. Kept when the helper's access is removed:
    /// its process is then a helper with no access, never the local user.
    processes: Mutex<HashMap<String, HelperProcess>>,
}

impl HelperConnections {
    /// Binds `client` to the helper `key` for the connection's life. False
    /// when it is already another helper's.
    pub(crate) fn bind(&self, client: u64, key: &str) -> bool {
        let mut bound = self.bound.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        match bound.get(&client) {
            Some(existing) => existing == key,
            None => {
                bound.insert(client, key.to_string());
                self.count.store(bound.len(), Ordering::Release);
                true
            }
        }
    }

    /// The helper `client` is bound to.
    pub(crate) fn get(&self, client: u64) -> Option<String> {
        if self.count.load(Ordering::Acquire) == 0 {
            return None;
        }
        self.bound.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(&client).cloned()
    }

    /// The connection `client` is gone.
    pub(crate) fn forget(&self, client: u64) {
        if self.count.load(Ordering::Acquire) == 0 {
            return;
        }
        let mut bound = self.bound.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        bound.remove(&client);
        self.count.store(bound.len(), Ordering::Release);
    }

    /// Names the process of the helper `key`. False when no such process
    /// lives (`start_of` reads a process's start).
    pub(crate) fn set_process(
        &self,
        key: &str,
        pid: u32,
        start_of: impl Fn(u32) -> Option<ProcessStart>,
        reads_starts: bool,
    ) -> bool {
        let start = start_of(pid);
        if pid <= 1 || (reads_starts && start.is_none()) {
            return false;
        }
        let mut processes =
            self.processes.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if processes.len() >= MAX_HELPER_PROCESSES && reads_starts {
            processes.retain(|_, process| start_of(process.pid) == process.start);
        }
        if processes.len() >= MAX_HELPER_PROCESSES && !processes.contains_key(key) {
            return false;
        }
        processes.insert(key.to_string(), HelperProcess { pid, start });
        self.process_count.store(processes.len(), Ordering::Release);
        true
    }

    /// The helper whose process is `pid` or one of its ancestors
    /// (`parent_of` reads a process's parent, `start_of` its start).
    pub(crate) fn helper_of_process(
        &self,
        pid: u32,
        parent_of: impl Fn(u32) -> Option<u32>,
        start_of: impl Fn(u32) -> Option<ProcessStart>,
    ) -> Option<String> {
        if self.process_count.load(Ordering::Acquire) == 0 {
            return None;
        }
        let named: Vec<(String, HelperProcess)> = self
            .processes
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .map(|(key, process)| (key.clone(), *process))
            .collect();
        let mut current = pid;
        for _ in 0..MAX_ANCESTORS {
            if current <= 1 {
                return None;
            }
            for (key, process) in &named {
                if process.pid == current && start_of(current) == process.start {
                    return Some(key.clone());
                }
            }
            current = parent_of(current)?;
        }
        None
    }
}
