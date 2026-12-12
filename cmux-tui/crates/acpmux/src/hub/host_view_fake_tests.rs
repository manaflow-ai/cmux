//! Tests only: agent hosts as records and held locks, with no process behind them
//! (`host_view.rs`).

use std::collections::HashMap;

/// Tests: agent hosts that are records and held locks in a folder of the test's own, with no
/// process behind them. The lock is the test's own open file, as a host holds its own.
pub(crate) struct FakeHosts {
    dir: tempfile::TempDir,
    locks: HashMap<String, std::fs::File>,
}

impl FakeHosts {
    const NONCE: &'static str = "00ff";

    pub(crate) fn new() -> Self {
        let dir = tempfile::tempdir().expect("a temporary hosts folder");
        crate::agent_host::ensure_private_dir(dir.path()).expect("a private hosts folder");
        Self { dir, locks: HashMap::new() }
    }

    pub(crate) fn dir(&self) -> &std::path::Path {
        self.dir.path()
    }

    fn lock_path(&self, id: &str) -> std::path::PathBuf {
        self.dir.path().join(format!("{id}.{}.live", Self::NONCE))
    }

    /// A host starts for chat `id`: its lock is taken, then its record is written.
    pub(crate) fn start(&mut self, id: &str) {
        let lock = std::fs::File::create(self.lock_path(id)).expect("the host's lock file");
        lock.lock().expect("the host's lock");
        self.locks.insert(id.to_owned(), lock);
        let record = crate::agent_host::HostRecord {
            record_version: crate::agent_host::RECORD_VERSION,
            session_id: id.to_owned(),
            incarnation: format!("inc-{id}"),
            host_pid: std::process::id(),
            start_nonce: Self::NONCE.to_owned(),
            harness_pid: None,
            owner_token: "token".to_owned(),
            caller_token: None,
            protocol_min: crate::agent_host::PROTOCOL_MIN,
            protocol_max: crate::agent_host::PROTOCOL_MAX,
            host_build: "test".to_owned(),
            socket: crate::agent_host::socket_path(self.dir.path(), id),
            claude_translator: false,
            host_level: crate::agent_host::HOST_LEVEL,
            holder: None,
            local_chatgpt_expiry: None,
            local_kimi_expiry: None,
        };
        let path = crate::agent_host::record_path(self.dir.path(), id);
        crate::agent_host::write_record_atomic(&path, &record).expect("the host's record");
    }

    /// The host of `id` lets go of its lock and nothing else: killed, its record left behind.
    pub(crate) fn kill(&mut self, id: &str) {
        if let Some(lock) = self.locks.remove(id) {
            // An explicit unlock, not only a close: a process another test starts meanwhile
            // copies every open descriptor until its exec, and would keep the lock held.
            lock.unlock().expect("the host's lock is let go");
        }
    }

    /// The host of `id` ends as a host does (`agent_host::remove_own_artifacts`): its record
    /// goes first, its lock last.
    pub(crate) fn exit(&mut self, id: &str) {
        let _ = std::fs::remove_file(crate::agent_host::record_path(self.dir.path(), id));
        self.kill(id);
        let _ = std::fs::remove_file(self.lock_path(id));
    }
}
