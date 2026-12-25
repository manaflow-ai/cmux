//! What earlier imports into this build did: per source install, the
//! workspaces already made (so a rerun makes none twice) and each run's
//! backup; and whether the first-launch offer was answered.
//!
//! `<import dir>/ledger.json`, written whole and atomically.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The ledger's format version; a newer one is never written over.
pub const VERSION: u32 = 1;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ledger {
    pub version: u32,
    /// The first-launch offer was shown and answered (imported or not now).
    #[serde(default)]
    pub offer_answered: bool,
    /// Per source install key.
    #[serde(default)]
    pub sources: BTreeMap<String, Source>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Source {
    /// Source workspace key -> the workspace made for it here.
    #[serde(default)]
    pub workspaces: BTreeMap<String, String>,
    /// Browser profile names made from this source.
    #[serde(default)]
    pub browser_profiles: Vec<String>,
    /// Every run: when (ms) and its backup folder.
    #[serde(default)]
    pub runs: Vec<Run>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Run {
    pub at_ms: u64,
    pub backup: Option<PathBuf>,
    pub written: usize,
}

/// The ledger file in `import_dir`.
pub fn path(import_dir: &Path) -> PathBuf {
    import_dir.join("ledger.json")
}

/// The ledger; `Err` when it is from a newer cmux or unreadable (then it is
/// never written over).
pub fn load(import_dir: &Path) -> Result<Ledger, String> {
    let file = path(import_dir);
    let text = match std::fs::read_to_string(&file) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(Ledger { version: VERSION, ..Ledger::default() });
        }
        Err(error) => return Err(format!("{}: {error}", file.display())),
    };
    let ledger: Ledger =
        serde_json::from_str(&text).map_err(|error| format!("{}: {error}", file.display()))?;
    if ledger.version > VERSION {
        return Err(format!("{} is from a newer cmux", file.display()));
    }
    Ok(ledger)
}

pub fn save(import_dir: &Path, ledger: &Ledger) -> Result<(), String> {
    let text = serde_json::to_string_pretty(ledger).map_err(|error| error.to_string())?;
    crate::apply::write_atomic(&path(import_dir), text.as_bytes())
}

impl Ledger {
    /// Source workspace keys already made from `source`.
    pub fn done_workspaces(&self, source: &str) -> Vec<String> {
        self.sources
            .get(source)
            .map(|source| source.workspaces.keys().cloned().collect())
            .unwrap_or_default()
    }
}

#[cfg(test)]
#[path = "ledger_tests.rs"]
mod tests;
