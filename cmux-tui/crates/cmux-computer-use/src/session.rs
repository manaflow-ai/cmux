//! Agent sessions as the worker sees them, kept across worker restarts so
//! an agent never loses its grants or repeats an action because the worker
//! went away under it.
//!
//! - The session key comes from acpmux (the agent session id), not from the
//!   connection: a reconnect after a worker restart resumes the same session.
//! - "Allow for this session" grants and saved approvals are written to the
//!   state directory before the answer returns.
//! - Every acting call carries a `call_id`; its result is kept for
//!   [`CALL_MEMORY`] so a call the bridge retries after a dropped connection
//!   returns the first result instead of clicking twice.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::policy::SavedApprovals;

/// How long a finished call's result is kept for a retry.
pub const CALL_MEMORY: Duration = Duration::from_secs(600);
/// How many finished calls are kept per session.
const CALL_MEMORY_MAX: usize = 64;
/// A session grant lasts this long after its last use.
pub const SESSION_GRANT_IDLE: Duration = Duration::from_secs(8 * 3600);

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct SessionFile {
    /// app id -> last use, unix seconds.
    grants: HashMap<String, u64>,
    /// Acting calls, newest last: started (no result yet) or finished.
    calls: VecDeque<CallRecord>,
}

impl SessionFile {
    /// Keep retry results only within the existing retry window.
    fn prune_calls(&mut self, at: u64) -> bool {
        let cutoff = at.saturating_sub(CALL_MEMORY.as_secs());
        let before = self.calls.len();
        self.calls.retain(|call| call.at >= cutoff);
        self.calls.len() != before
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct CallRecord {
    id: String,
    /// Unix seconds when it started.
    at: u64,
    /// The finished call's result; `None` while it runs, or when the worker
    /// stopped before it finished.
    result: Option<String>,
}

/// What a retried `call_id` finds.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Prior {
    /// Never seen: run it.
    New,
    /// Finished: return this result without acting again.
    Finished(String),
    /// Started by an earlier worker that stopped before it answered: it may
    /// have acted, so it is not run again.
    Interrupted,
}

struct Session {
    file: SessionFile,
}

/// The sessions and saved approvals of one machine.
pub struct Sessions {
    dir: Option<PathBuf>,
    state: Mutex<State>,
}

struct State {
    saved: SavedApprovals,
    sessions: HashMap<String, Session>,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// The file of a session key: its safe characters (at most 64) and a hash
/// of the whole key, so any key (`remote:mini:abc`, or a hostile one) maps
/// to one plain file name inside the sessions folder.
fn file_name(key: &str) -> String {
    let safe: String = key
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .take(64)
        .collect();
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in key.bytes() {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{safe}-{hash:016x}.json")
}

impl Sessions {
    /// `dir`: where state is kept (0700); `None` keeps it in memory (tests).
    pub fn open(dir: Option<&Path>) -> Self {
        let saved = dir
            .and_then(|d| std::fs::read(d.join("approvals.json")).ok())
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        if let Some(d) = dir {
            create_private_dir(&d.join("sessions"));
        }
        Self {
            dir: dir.map(Path::to_path_buf),
            state: Mutex::new(State { saved, sessions: HashMap::new() }),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn saved(&self) -> SavedApprovals {
        self.lock().saved.clone()
    }

    pub fn update_saved(&self, f: impl FnOnce(&mut SavedApprovals)) {
        let mut state = self.lock();
        f(&mut state.saved);
        if let Some(dir) = &self.dir
            && let Ok(bytes) = serde_json::to_vec_pretty(&state.saved)
        {
            write_private(&dir.join("approvals.json"), &bytes);
        }
    }

    fn session<'a>(&self, state: &'a mut State, key: &str) -> &'a mut Session {
        state.sessions.entry(key.to_string()).or_insert_with(|| {
            let mut file: SessionFile = self
                .dir
                .as_ref()
                .and_then(|d| std::fs::read(d.join("sessions").join(file_name(key))).ok())
                .and_then(|b| serde_json::from_slice(&b).ok())
                .unwrap_or_default();
            if file.prune_calls(now()) {
                self.persist(key, &file);
            }
            Session { file }
        })
    }

    pub fn has_grant(&self, key: &str, app_id: &str) -> bool {
        let mut state = self.lock();
        let session = self.session(&mut state, key);
        let idle = SESSION_GRANT_IDLE.as_secs();
        let now = now();
        session
            .file
            .grants
            .get(&app_id.to_ascii_lowercase())
            .is_some_and(|last| now.saturating_sub(*last) < idle)
    }

    pub fn grant(&self, key: &str, app_id: &str) {
        let mut state = self.lock();
        let session = self.session(&mut state, key);
        let at = now();
        session.file.grants.insert(app_id.to_ascii_lowercase(), at);
        session.file.prune_calls(at);
        self.persist(key, &session.file);
    }

    /// Refreshes the grant's idle clock after a use.
    pub fn touch(&self, key: &str, app_id: &str) {
        let mut state = self.lock();
        let session = self.session(&mut state, key);
        if let Some(t) = session.file.grants.get_mut(&app_id.to_ascii_lowercase()) {
            *t = now();
        }
    }

    pub fn revoke_all(&self, key: Option<&str>) {
        let mut state = self.lock();
        let keys: Vec<String> = match key {
            Some(k) => vec![k.to_string()],
            None => state.sessions.keys().cloned().collect(),
        };
        let at = now();
        for k in &keys {
            let session = self.session(&mut state, k);
            session.file.grants.clear();
            session.file.prune_calls(at);
            self.persist(k, &session.file);
        }
        // Sessions this worker has not loaded: their grants go too (their call
        // records stay, so a retried call still never acts twice).
        if key.is_none()
            && let Some(dir) = &self.dir
            && let Ok(entries) = std::fs::read_dir(dir.join("sessions"))
        {
            let loaded: std::collections::HashSet<String> =
                keys.iter().map(|k| file_name(k)).collect();
            for e in entries.flatten() {
                let name = e.file_name().to_string_lossy().into_owned();
                if loaded.contains(&name) || !name.ends_with(".json") {
                    continue;
                }
                let Ok(bytes) = std::fs::read(e.path()) else { continue };
                let Ok(mut file) = serde_json::from_slice::<SessionFile>(&bytes) else { continue };
                file.grants.clear();
                file.prune_calls(at);
                if let Ok(bytes) = serde_json::to_vec(&file) {
                    write_private(&e.path(), &bytes);
                }
            }
        }
        // Serialize the on-disk revocation with other session writes.
        drop(state);
    }

    /// What an earlier attempt of `call_id` left: a result, an interrupted
    /// start (from a worker that stopped), or nothing.
    pub fn prior(&self, key: &str, call_id: &str) -> Prior {
        let mut state = self.lock();
        let session = self.session(&mut state, key);
        if session.file.prune_calls(now()) {
            self.persist(key, &session.file);
        }
        match session.file.calls.iter().find(|c| c.id == call_id) {
            None => Prior::New,
            Some(CallRecord { result: Some(result), .. }) => Prior::Finished(result.clone()),
            Some(CallRecord { result: None, .. }) => Prior::Interrupted,
        }
    }

    /// Records, on disk, that an acting call starts, before it acts.
    pub fn begin(&self, key: &str, call_id: &str) -> std::io::Result<()> {
        self.record(key, call_id, None)
    }

    /// Records the result. If persistence fails, the earlier start still
    /// prevents replay after a restart within the existing retention window.
    pub fn remember(&self, key: &str, call_id: &str, result: String) {
        let _ = self.record(key, call_id, Some(result));
    }

    fn record(&self, key: &str, call_id: &str, result: Option<String>) -> std::io::Result<()> {
        let mut state = self.lock();
        let session = self.session(&mut state, key);
        let mut file = session.file.clone();
        let at = now();
        file.prune_calls(at);
        file.calls.retain(|c| c.id != call_id);
        file.calls.push_back(CallRecord { id: call_id.to_string(), at, result });
        while file.calls.len() > CALL_MEMORY_MAX {
            file.calls.pop_front();
        }
        self.persist_checked(key, &file)?;
        session.file = file;
        Ok(())
    }

    fn persist(&self, key: &str, file: &SessionFile) {
        let _ = self.persist_checked(key, file);
    }

    fn persist_checked(&self, key: &str, file: &SessionFile) -> std::io::Result<()> {
        if let Some(dir) = &self.dir {
            let bytes = serde_json::to_vec(file).map_err(std::io::Error::other)?;
            write_private_checked(&dir.join("sessions").join(file_name(key)), &bytes)?;
        }
        Ok(())
    }
}

fn create_private_dir(path: &Path) {
    let _ = std::fs::create_dir_all(path);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700));
    }
}

/// Writes through a temp file and a rename, 0600.
pub(crate) fn write_private(path: &Path, bytes: &[u8]) {
    let _ = write_private_checked(path, bytes);
}

fn write_private_checked(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    let written = {
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&tmp)
                .and_then(|mut f| f.write_all(bytes))
        }
        #[cfg(not(unix))]
        {
            std::fs::write(&tmp, bytes)
        }
    };
    written?;
    std::fs::rename(&tmp, path)
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
