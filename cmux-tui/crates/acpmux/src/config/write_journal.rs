use serde::{Deserialize, Serialize};

fn default_serve_paused_reads() -> bool {
    true
}

/// `writeJournal` in config.json: `enabled` is off by default; when enabled, `servePausedReads`
/// defaults to on (`false` opts out).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WriteJournalConfig {
    #[serde(default)]
    pub enabled: bool,
    /// RFD 0144 piece 2: also answer the app's and phone's file tree, file and search reads of a
    /// paused machine from its replica and journal, with no wake. Needs `enabled`; on by default
    /// (`false` opts out).
    #[serde(default = "default_serve_paused_reads")]
    pub serve_paused_reads: bool,
}

impl Default for WriteJournalConfig {
    fn default() -> Self {
        Self { enabled: false, serve_paused_reads: default_serve_paused_reads() }
    }
}

impl WriteJournalConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}
