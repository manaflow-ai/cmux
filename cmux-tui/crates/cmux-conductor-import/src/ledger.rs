//! What earlier imports made, so a rerun is safe: a workspace recorded as
//! done never comes over twice, and one a run was cut off making (pending)
//! is closed and made again. Modeled on the classic migration's ledger.

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

/// The ledger layout this build writes.
pub const VERSION: u32 = 1;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ledger {
    pub version: u32,
    /// Completed runs.
    pub runs: u32,
    /// By Conductor repo id: the project path it became.
    #[serde(default)]
    pub projects: BTreeMap<String, String>,
    /// By Conductor workspace id.
    #[serde(default)]
    pub workspaces: BTreeMap<String, Entry>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub stage: Stage,
    /// The cmux workspace made for it, once made.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cmux_workspace: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Stage {
    /// A run started making it and has not finished.
    Pending,
    Done,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Load {
    /// No ledger yet: nothing was imported.
    None,
    Ledger(Ledger),
    /// Written by a newer cmux: left alone.
    Newer(u32),
    Unreadable(String),
}

impl Ledger {
    pub fn new() -> Self {
        Self { version: VERSION, ..Self::default() }
    }

    pub fn load(path: &Path) -> Load {
        match std::fs::read(path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Load::None,
            Err(error) => Load::Unreadable(error.to_string()),
            Ok(bytes) => Self::decode(&bytes),
        }
    }

    pub fn decode(bytes: &[u8]) -> Load {
        #[derive(Deserialize)]
        struct Header {
            version: u32,
        }
        match serde_json::from_slice::<Ledger>(bytes) {
            Ok(ledger) if ledger.version > VERSION => Load::Newer(ledger.version),
            Ok(ledger) => match ledger.damage() {
                None => Load::Ledger(ledger),
                Some(reason) => Load::Unreadable(reason),
            },
            Err(error) => match serde_json::from_slice::<Header>(bytes) {
                Ok(header) if header.version > VERSION => Load::Newer(header.version),
                _ => Load::Unreadable(error.to_string()),
            },
        }
    }

    /// Why a ledger that parses still cannot be trusted, if it cannot: a done
    /// workspace that names no cmux workspace (the plan would call it closed
    /// and offer it again, so a rerun could make it twice), or an entry that
    /// names an empty one. Nothing this build records looks like that.
    fn damage(&self) -> Option<String> {
        self.workspaces.iter().find_map(|(workspace, entry)| {
            match (entry.stage, entry.cmux_workspace.as_deref()) {
                (_, Some("")) => {
                    Some(format!("workspace {workspace} names an empty cmux workspace"))
                }
                (Stage::Done, None) => {
                    Some(format!("done workspace {workspace} names no cmux workspace"))
                }
                _ => None,
            }
        })
    }

    /// Writes the ledger whole or not at all (a temporary file renamed over).
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let bytes = serde_json::to_vec_pretty(self).map_err(std::io::Error::other)?;
        let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
        std::fs::write(&temporary, bytes)?;
        std::fs::rename(&temporary, path)
    }

    pub fn mark_pending(&mut self, workspace: &str) {
        self.workspaces
            .insert(workspace.into(), Entry { stage: Stage::Pending, cmux_workspace: None });
    }

    pub fn mark_done(&mut self, workspace: &str, cmux_workspace: &str) {
        self.workspaces.insert(
            workspace.into(),
            Entry { stage: Stage::Done, cmux_workspace: Some(cmux_workspace.into()) },
        );
    }
}

#[cfg(test)]
#[path = "ledger_tests.rs"]
mod tests;
