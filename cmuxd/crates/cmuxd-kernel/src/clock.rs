use cmuxd_proto::{AgentSessionId, PaneId, ScreenId, TabId, TerminalId, WorkspaceId};
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

/// Pluggable clock for deterministic kernel timestamping.
pub trait Clock: Send + Sync {
    fn now_ms(&self) -> u64;
}

/// Real wall-clock implementation for production daemon usage.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_ms(&self) -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0)
    }
}

/// Deterministic clock for simulation and unit tests.
#[derive(Debug)]
pub struct ManualClock {
    now: AtomicU64,
}

impl ManualClock {
    pub fn new(start_ms: u64) -> Self {
        Self {
            now: AtomicU64::new(start_ms),
        }
    }

    pub fn advance(&self, delta_ms: u64) -> u64 {
        self.now.fetch_add(delta_ms, Ordering::Relaxed) + delta_ms
    }
}

impl Clock for ManualClock {
    fn now_ms(&self) -> u64 {
        self.now.load(Ordering::Relaxed)
    }
}

/// Pluggable ID generator enabling deterministic simulation and replay.
pub trait IdGenerator: Send {
    fn next_workspace(&mut self) -> WorkspaceId;
    fn next_screen(&mut self) -> ScreenId;
    fn next_pane(&mut self) -> PaneId;
    fn next_split(&mut self) -> u64;
    fn next_tab(&mut self) -> TabId;
    fn next_terminal(&mut self) -> TerminalId;
    fn next_agent(&mut self) -> AgentSessionId;
}

/// Monotonic counter-based ID generator.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SeqIdGen {
    pub workspace: u64,
    pub screen: u64,
    pub pane: u64,
    #[serde(default)]
    pub split: u64,
    pub tab: u64,
    pub terminal: u64,
    pub agent: u64,
}

impl SeqIdGen {
    pub fn new() -> Self {
        Self::default()
    }
}

impl IdGenerator for SeqIdGen {
    fn next_workspace(&mut self) -> WorkspaceId {
        self.workspace += 1;
        WorkspaceId::from_counter(self.workspace)
    }

    fn next_screen(&mut self) -> ScreenId {
        self.screen += 1;
        ScreenId::from_counter(self.screen)
    }

    fn next_pane(&mut self) -> PaneId {
        self.pane += 1;
        PaneId::from_counter(self.pane)
    }

    fn next_split(&mut self) -> u64 {
        self.split += 1;
        self.split
    }

    fn next_tab(&mut self) -> TabId {
        self.tab += 1;
        TabId::from_counter(self.tab)
    }

    fn next_terminal(&mut self) -> TerminalId {
        self.terminal += 1;
        TerminalId::from_counter(self.terminal)
    }

    fn next_agent(&mut self) -> AgentSessionId {
        self.agent += 1;
        AgentSessionId::from_counter(self.agent)
    }
}
