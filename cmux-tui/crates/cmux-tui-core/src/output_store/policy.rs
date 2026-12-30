//! Persistence mode and byte-budget settings for the terminal output store.

use std::sync::Arc;

use super::{
    FULL_DEFAULT_MAX_PER_TERMINAL_BYTES, FULL_DEFAULT_MAX_TOTAL_BYTES, MIN_CAP_BYTES,
    PERSISTENCE_MODE_ENV, SNAPSHOT_DEFAULT_MAX_TOTAL_BYTES, memory_budget, parked_trim, snapshot,
};
use crate::Mux;

/// `cmux-next.json` key: `memory`, `snapshot` (default) or `full`.
pub(crate) const PERSISTENCE_MODE_SETTING: &str = "terminal.persistence.mode";
/// `cmux-next.json` key: disk cap per terminal in bytes (mode default when unset).
pub(crate) const PERSISTENCE_MAX_PER_TERMINAL_SETTING: &str =
    "terminal.persistence.maxBytesPerTerminal";
/// `cmux-next.json` key: disk cap across terminals in bytes (mode default when unset).
pub(crate) const PERSISTENCE_MAX_TOTAL_SETTING: &str = "terminal.persistence.maxTotalBytes";

/// What the store writes to disk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PersistenceMode {
    /// Memory only: no output files.
    Memory,
    /// One compressed screen+scrollback snapshot per terminal (default).
    Snapshot,
    /// The snapshot plus every output byte in per-terminal segment files.
    Full,
}

impl PersistenceMode {
    pub(crate) fn parse(value: &str) -> Option<Self> {
        match value {
            "memory" => Some(Self::Memory),
            "snapshot" => Some(Self::Snapshot),
            "full" => Some(Self::Full),
            _ => None,
        }
    }

    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Memory => "memory",
            Self::Snapshot => "snapshot",
            Self::Full => "full",
        }
    }
}

/// The effective persistence settings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct PersistencePolicy {
    pub(crate) mode: PersistenceMode,
    /// Full mode: segment bytes per terminal. Snapshot mode: max
    /// uncompressed replay per snapshot.
    pub(crate) max_bytes_per_terminal: u64,
    pub(crate) max_total_bytes: u64,
    /// Total scrollback RAM
    /// (`terminal.scrollback.maxTotalMemoryBytes`).
    pub(crate) memory_total_bytes: u64,
    /// Parked snapshots' disk budget (`terminal.persistence.parkedMaxTotalBytes`, `parked_trim.rs`).
    pub(crate) parked_max_total_bytes: u64,
    /// No parked trim rewrites below this free disk (`terminal.persistence.minFreeDiskBytes`).
    pub(crate) min_free_disk_bytes: u64,
}

impl PersistencePolicy {
    pub(crate) fn resolve(
        mode: Option<&str>,
        per_terminal: Option<u64>,
        total: Option<u64>,
    ) -> Self {
        let mode = mode.and_then(PersistenceMode::parse).unwrap_or(PersistenceMode::Snapshot);
        let (default_per_terminal, default_total) = match mode {
            PersistenceMode::Memory => (0, 0),
            PersistenceMode::Snapshot => {
                (snapshot::MAX_SNAPSHOT_REPLAY_BYTES as u64, SNAPSHOT_DEFAULT_MAX_TOTAL_BYTES)
            }
            PersistenceMode::Full => {
                (FULL_DEFAULT_MAX_PER_TERMINAL_BYTES, FULL_DEFAULT_MAX_TOTAL_BYTES)
            }
        };
        let memory_total_bytes = memory_budget::DEFAULT_MEMORY_TOTAL_BYTES;
        if mode == PersistenceMode::Memory {
            return Self {
                mode,
                max_bytes_per_terminal: 0,
                max_total_bytes: 0,
                memory_total_bytes,
                parked_max_total_bytes: parked_trim::DEFAULT_PARKED_MAX_TOTAL_BYTES,
                min_free_disk_bytes: parked_trim::DEFAULT_MIN_FREE_DISK_BYTES,
            };
        }
        let max_total_bytes = total.unwrap_or(default_total).max(MIN_CAP_BYTES);
        let max_bytes_per_terminal =
            per_terminal.unwrap_or(default_per_terminal).max(MIN_CAP_BYTES).min(max_total_bytes);
        Self {
            mode,
            max_bytes_per_terminal,
            max_total_bytes,
            memory_total_bytes,
            parked_max_total_bytes: parked_trim::DEFAULT_PARKED_MAX_TOTAL_BYTES,
            min_free_disk_bytes: parked_trim::DEFAULT_MIN_FREE_DISK_BYTES,
        }
    }

    /// The policy from the environment override, else the settings owner.
    pub(crate) fn current(mux: &Arc<Mux>) -> Self {
        let env_mode = std::env::var(PERSISTENCE_MODE_ENV).ok();
        let (mode, per_terminal, total, memory, parked) = mux.with_settings(|state| {
            let value = |key: &str| {
                state.get(&cmux_config::Target::Key(key.to_string())).row.and_then(|row| row.value)
            };
            (
                value(PERSISTENCE_MODE_SETTING).and_then(|value| value.as_str().map(str::to_owned)),
                value(PERSISTENCE_MAX_PER_TERMINAL_SETTING).as_ref().and_then(byte_count),
                value(PERSISTENCE_MAX_TOTAL_SETTING).as_ref().and_then(byte_count),
                value(memory_budget::MEMORY_TOTAL_SETTING).as_ref().and_then(byte_count),
                (
                    value(parked_trim::PARKED_MAX_TOTAL_SETTING).as_ref().and_then(byte_count),
                    value(parked_trim::MIN_FREE_DISK_SETTING).as_ref().and_then(byte_count),
                ),
            )
        });
        let mut policy =
            Self::resolve(env_mode.as_deref().or(mode.as_deref()), per_terminal, total);
        let env_memory = std::env::var(memory_budget::MEMORY_TOTAL_ENV)
            .ok()
            .and_then(|value| value.parse::<u64>().ok());
        if let Some(memory) = env_memory.or(memory) {
            policy.memory_total_bytes = memory;
        }
        if let Some(bytes) = parked.0 {
            policy.parked_max_total_bytes = bytes;
        }
        if let Some(bytes) = parked.1 {
            policy.min_free_disk_bytes = bytes;
        }
        policy
    }
}

/// A byte count setting: the schema stores a number, possibly fractional.
fn byte_count(value: &serde_json::Value) -> Option<u64> {
    value.as_u64().or_else(|| {
        let value = value.as_f64()?;
        // Truncation is the intent: the setting is a whole number of bytes.
        #[allow(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "a finite non-negative f64 floors to a whole byte count; `as` saturates"
        )]
        (value.is_finite() && value >= 0.0).then(|| value.floor() as u64)
    })
}
