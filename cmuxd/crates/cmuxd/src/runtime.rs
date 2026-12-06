use cmuxd_agent::AgentEngine;
use cmuxd_kernel::{
    EventLog, KernelCommand, KernelError, KernelState, ReplaySlice, SeqIdGen, SystemClock,
    read_journal_records, replay_from_snapshot, write_journal_record,
};
use cmuxd_proto::{ErrorEnvelope, EventRecord, EventSeq};
use cmuxd_term::TerminalManager;
use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;
use tokio::sync::broadcast;

pub struct KernelStore {
    pub state: KernelState,
    pub ids: SeqIdGen,
    pub log: EventLog,
    journal_file: Option<File>,
}

/// Shared runtime state wired into all `cmuxd` RPC handlers.
pub struct DaemonRuntime {
    pub kernel: Mutex<KernelStore>,
    pub terminals: TerminalManager,
    pub agents: AgentEngine,
    pub event_tx: broadcast::Sender<EventRecord>,
    pub socket_path: PathBuf,
    pub started_at: Instant,
}

impl DaemonRuntime {
    pub fn new(socket_path: PathBuf, state_dir: Option<&Path>) -> std::io::Result<Self> {
        let mut state = KernelState::new();
        let mut log = EventLog::new(4_096);
        let mut journal_file = None;

        if let Some(dir) = state_dir {
            fs::create_dir_all(dir)?;
            let journal_path = dir.join("kernel.journal.ndjson");
            if journal_path.is_file() {
                let file = File::open(&journal_path)?;
                let records = read_journal_records(BufReader::new(file))?;
                state = replay_from_snapshot(None, &records)
                    .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
                log.extend(records);
            }
            let file = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&journal_path)?;
            journal_file = Some(file);
        }

        let ids = seed_id_gen_from_state(&state);
        let (event_tx, _) = broadcast::channel(1024);

        Ok(Self {
            kernel: Mutex::new(KernelStore {
                state,
                ids,
                log,
                journal_file,
            }),
            terminals: TerminalManager::default(),
            agents: AgentEngine::new(),
            event_tx,
            socket_path,
            started_at: Instant::now(),
        })
    }

    pub fn apply_command(&self, cmd: KernelCommand) -> Result<Vec<EventRecord>, ErrorEnvelope> {
        let clock = SystemClock;
        let records = {
            let mut store = self.kernel.lock().unwrap();
            let KernelStore {
                state,
                ids,
                log,
                journal_file,
            } = &mut *store;
            let records = state.apply(cmd, ids, &clock).map_err(map_kernel_error)?;
            for rec in &records {
                log.append(rec.clone());
                if let Some(file) = journal_file.as_mut() {
                    let _ = write_journal_record(file, rec);
                    let _ = file.flush();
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
        self.kernel.lock().unwrap().log.events_after(after_seq)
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

/// Read current resident set size (RSS / Working Set) in bytes on Linux, macOS, and Windows.
pub fn process_rss_bytes() -> u64 {
    #[cfg(target_os = "linux")]
    {
        if let Ok(status) = fs::read_to_string("/proc/self/status") {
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
