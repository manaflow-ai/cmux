use cmuxd_agent::AgentEngine;
use cmuxd_conversations::{ClientHelloAuth, ClientRegistry, ConversationManager};
use cmuxd_kernel::{
    DurableKernelStore, EventLog, KernelCommand, KernelError, KernelState, ReplaySlice, SeqIdGen,
    SystemClock,
};
use cmuxd_proto::{ErrorEnvelope, EventRecord, EventSeq};
use cmuxd_term::TerminalManager;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::broadcast;

pub struct KernelStore {
    pub state: KernelState,
    pub ids: SeqIdGen,
    pub log: EventLog,
    durable: Option<DurableKernelStore>,
}

/// Shared runtime state wired into all `cmuxd` RPC handlers.
pub struct DaemonRuntime {
    pub kernel: Mutex<KernelStore>,
    pub terminals: TerminalManager,
    pub agents: AgentEngine,
    pub conversations: ConversationManager,
    pub frontend_auth: ClientHelloAuth,
    pub clients: ClientRegistry,
    pub event_tx: broadcast::Sender<EventRecord>,
    pub socket_path: PathBuf,
    pub state_dir: Option<PathBuf>,
    pub session_name: String,
    pub generation: u64,
    pub registry_id: String,
    pub started_at: Instant,
}

impl DaemonRuntime {
    pub fn new(socket_path: PathBuf, state_dir: Option<&Path>) -> std::io::Result<Self> {
        Self::with_session(socket_path, state_dir, "cmux-app".to_string())
    }

    pub fn with_session(
        socket_path: PathBuf,
        state_dir: Option<&Path>,
        session_name: String,
    ) -> std::io::Result<Self> {
        let mut state = KernelState::new();
        let mut log = EventLog::new(4_096);
        let mut durable = None;

        if let Some(dir) = state_dir {
            let (store, recovered_state, records) = DurableKernelStore::open(dir)?;
            state = recovered_state;
            log.extend(records);
            durable = Some(store);
        }

        let ids = seed_id_gen_from_state(&state);
        let terminals = TerminalManager::default();
        terminals.seed_counter(ids.terminal.saturating_add(1));
        let agents = AgentEngine::open(state_dir)?;
        let conversations = ConversationManager::open(state_dir);
        let frontend_auth = ClientHelloAuth::default();
        let clients = ClientRegistry::default();
        let (event_tx, _) = broadcast::channel(1024);
        let generation = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| (d.as_millis() as u64).max(1))
            .unwrap_or(1);
        let registry_id = load_or_create_registry_id(state_dir, &session_name);

        Ok(Self {
            kernel: Mutex::new(KernelStore {
                state,
                ids,
                log,
                durable,
            }),
            terminals,
            agents,
            conversations,
            frontend_auth,
            clients,
            event_tx,
            socket_path,
            state_dir: state_dir.map(Path::to_path_buf),
            session_name,
            generation,
            registry_id,
            started_at: Instant::now(),
        })
    }

    pub fn workspace_revision(&self) -> u64 {
        self.lock_kernel().state.head_seq.0
    }

    pub fn lock_kernel(&self) -> MutexGuard<'_, KernelStore> {
        self.kernel.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn apply_command(&self, cmd: KernelCommand) -> Result<Vec<EventRecord>, ErrorEnvelope> {
        let clock = SystemClock;
        let records = {
            let mut store = self.lock_kernel();
            let KernelStore {
                state,
                ids,
                log,
                durable,
            } = &mut *store;
            let records = state.apply(cmd, ids, &clock).map_err(map_kernel_error)?;
            for rec in &records {
                log.append(rec.clone());
                if let Some(wal) = durable.as_mut() {
                    let _ = wal.append(rec, state);
                }
            }
            records
        };
        for rec in &records {
            let _ = self.event_tx.send(rec.clone());
        }
        Ok(records)
    }

    pub fn events_after(&self, after_seq: EventSeq) -> ReplaySlice {
        self.lock_kernel().log.events_after(after_seq)
    }

    /// Persist live terminal VT screens/CWDs/titles/sizes and mirror them into `KernelState`.
    pub fn checkpoint_terminals(&self, only_dirty: bool) {
        let Some(ref dir) = self.state_dir else {
            return;
        };
        let snaps = self.terminals.save_all_snapshots(dir, only_dirty);
        if snaps.is_empty() {
            return;
        }
        let mut store = self.lock_kernel();
        for s in snaps {
            store.state.sync_terminal_runtime(
                &s.terminal_id,
                s.cwd.as_deref(),
                s.cols,
                s.rows,
                s.title.as_deref(),
            );
        }
    }

    /// Compact kernel & agent snapshots cleanly (called on graceful shutdown or explicit flush).
    pub fn compact_all(&self) {
        {
            let mut store = self.lock_kernel();
            let KernelStore { state, durable, .. } = &mut *store;
            if let Some(wal) = durable.as_mut() {
                let _ = wal.compact(state);
            }
        }
        let _ = self.agents.compact_store();
        self.conversations.flush();
    }

    pub fn uptime_ms(&self) -> u64 {
        self.started_at.elapsed().as_millis() as u64
    }
}

fn map_kernel_error(err: KernelError) -> ErrorEnvelope {
    match err {
        KernelError::NotFound(msg) => ErrorEnvelope::not_found(msg),
        KernelError::InvalidState(msg) => ErrorEnvelope::new("invalid_state", msg),
        KernelError::SequenceMismatch { expected, got } => {
            ErrorEnvelope::internal(format!("sequence mismatch: expected {expected}, got {got}"))
        }
    }
}

fn seed_id_gen_from_state(state: &KernelState) -> SeqIdGen {
    SeqIdGen {
        workspace: max_counter(state.workspaces.keys().map(|k| k.as_str())),
        screen: max_counter(state.screens.keys().map(|k| k.as_str())),
        pane: max_counter(state.panes.keys().map(|k| k.as_str())),
        tab: max_counter(state.tabs.keys().map(|k| k.as_str())),
        terminal: max_counter(state.terminals.keys().map(|k| k.as_str())),
        agent: max_counter(state.agents.keys().map(|k| k.as_str())),
    }
}

fn max_counter<'a, I: Iterator<Item = &'a str>>(iter: I) -> u64 {
    iter.filter_map(|s| s.rsplit('-').next()?.parse::<u64>().ok())
        .max()
        .unwrap_or(0)
}

fn load_or_create_registry_id(state_dir: Option<&Path>, session_name: &str) -> String {
    if let Some(dir) = state_dir {
        let path = dir.join("registry_id");
        if let Ok(existing) = std::fs::read_to_string(&path) {
            let trimmed = existing.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
        let id = deterministic_uuid(session_name);
        let _ = std::fs::create_dir_all(dir);
        let _ = std::fs::write(&path, &id);
        return id;
    }
    deterministic_uuid(session_name)
}

fn deterministic_uuid(seed: &str) -> String {
    let mut h1: u64 = 0xcbf2_9ce4_8422_2325;
    let mut h2: u64 = 0x8422_2325_cbf2_9ce4;
    for b in seed.bytes() {
        h1 ^= u64::from(b);
        h1 = h1.wrapping_mul(0x0100_0000_01b3);
        h2 = h2.wrapping_mul(0x0100_0000_01b3) ^ u64::from(b);
    }
    format!(
        "{:08x}-{:04x}-4{:03x}-8{:03x}-{:012x}",
        (h1 >> 32) as u32,
        ((h1 >> 16) & 0xffff) as u16,
        (h1 & 0x0fff) as u16,
        ((h2 >> 48) & 0x0fff) as u16,
        h2 & 0xffff_ffff_ffff
    )
}

/// Read current resident set size (RSS / Working Set) in bytes on Linux, macOS, and Windows.
pub fn process_rss_bytes() -> u64 {
    #[cfg(target_os = "linux")]
    {
        if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("VmRSS:")
                    && let Some(kb) = rest
                        .split_whitespace()
                        .next()
                        .and_then(|n| n.parse::<u64>().ok())
                {
                    return kb * 1024;
                }
            }
        }
    }

    #[cfg(unix)]
    {
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
        if rc == 0 && usage.ru_maxrss > 0 {
            #[cfg(target_os = "macos")]
            {
                return usage.ru_maxrss as u64;
            }
            #[cfg(not(target_os = "macos"))]
            {
                return (usage.ru_maxrss as u64) * 1024;
            }
        }
        0
    }

    #[cfg(windows)]
    {
        windows_working_set_bytes()
    }
}

#[cfg(windows)]
fn windows_working_set_bytes() -> u64 {
    #[repr(C)]
    #[allow(non_snake_case)]
    struct ProcessMemoryCounters {
        cb: u32,
        PageFaultCount: u32,
        PeakWorkingSetSize: usize,
        WorkingSetSize: usize,
        QuotaPeakPagedPoolUsage: usize,
        QuotaPagedPoolUsage: usize,
        QuotaPeakNonPagedPoolUsage: usize,
        QuotaNonPagedPoolUsage: usize,
        PagefileUsage: usize,
        PeakPagefileUsage: usize,
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetCurrentProcess() -> *mut core::ffi::c_void;
        fn K32GetProcessMemoryInfo(
            process: *mut core::ffi::c_void,
            counters: *mut ProcessMemoryCounters,
            cb: u32,
        ) -> i32;
    }

    let mut counters: ProcessMemoryCounters = unsafe { std::mem::zeroed() };
    counters.cb = std::mem::size_of::<ProcessMemoryCounters>() as u32;
    let ok = unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, counters.cb) };
    if ok != 0 {
        counters.WorkingSetSize as u64
    } else {
        0
    }
}
