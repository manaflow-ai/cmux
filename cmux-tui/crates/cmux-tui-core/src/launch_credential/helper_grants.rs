//! What each helper app may ask the daemon for.
//!
//! A helper's launch credential names the helper and nothing else
//! ([`super::Claims::helper`]). Its access level lives here, so the person
//! can narrow or remove it while the credential lives: every request reads
//! this table, and a change holds from the very next request. A helper key
//! with no entry has no access.
//!
//! Only the verified cmux app writes the table (`credential.mint` with
//! `helper`; the gate is `server/origin_gate.rs::check_credential_owner`).
//!
//! The table is saved beside the launch keys
//! (`<session state>/identity/helper-grants.json`) with the same private-file
//! treatment and the same trust rule: a file that another user owns, that is
//! not a plain file, that group or others could read, or that does not parse
//! gives an empty table, so nobody but this user's daemon hands a helper a
//! level. A daemon restart therefore neither raises nor drops a level. An
//! in-memory session keeps the table in memory.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use super::{KEY_DIRECTORY, read_trusted_bytes, valid_subject, write_private};

const GRANTS_FILE: &str = "helper-grants.json";
/// The longest display name kept for a helper.
pub(crate) const MAX_HELPER_NAME_CHARS: usize = 80;

/// What a helper may ask for, least to most.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum HelperAccess {
    /// Read the layout: workspaces, panes, tabs, titles, folders, agents'
    /// status. No terminal text, no chat text, no changes.
    See,
    /// What the `cmux` command line can do, except what only a person may.
    Control,
}

impl HelperAccess {
    pub(crate) const fn wire(self) -> &'static str {
        match self {
            Self::See => "see",
            Self::Control => "control",
        }
    }

    pub(crate) fn from_wire(wire: &str) -> Option<Self> {
        match wire {
            "see" => Some(Self::See),
            "control" => Some(Self::Control),
            _ => None,
        }
    }
}

/// One helper's entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct HelperGrant {
    pub access: HelperAccess,
    /// What the person calls the helper; for logs and lists only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// The file's JSON form: `{v: 1, helpers: {key: {access, name?}}}`.
#[derive(Serialize, Deserialize)]
struct Stored {
    v: u8,
    helpers: BTreeMap<String, serde_json::Value>,
}

pub(crate) struct HelperGrants {
    table: Mutex<BTreeMap<String, HelperGrant>>,
    /// None for an in-memory session.
    path: Option<PathBuf>,
}

impl HelperGrants {
    /// The table of the session whose state lives in `directory`; empty when
    /// there is no file or the file may not be trusted.
    pub(crate) fn load(directory: Option<&Path>) -> Self {
        let path = directory.map(|directory| directory.join(KEY_DIRECTORY).join(GRANTS_FILE));
        let table = path.as_deref().map(read_table).unwrap_or_default();
        Self { table: Mutex::new(table), path }
    }

    /// The helper's entry now; None is no access.
    pub(crate) fn get(&self, key: &str) -> Option<HelperGrant> {
        self.table.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(key).cloned()
    }

    /// Sets (`Some`) or removes (`None`) the helper's entry and saves the
    /// table. When the save fails, a change that narrows (a removal, or
    /// `control` to `see`) still holds for this run, and a change that widens
    /// does not hold at all: a restart never finds more than was saved.
    pub(crate) fn set(&self, key: &str, grant: Option<HelperGrant>) -> std::io::Result<()> {
        let mut table = self.table.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let before = table.get(key).map(|grant| grant.access);
        let after = grant.as_ref().map(|grant| grant.access);
        let mut next = table.clone();
        match grant {
            Some(grant) => next.insert(key.to_string(), grant),
            None => next.remove(key),
        };
        let saved = match self.path.as_deref() {
            Some(path) => write_table(path, &next),
            None => Ok(()),
        };
        if saved.is_ok() || after <= before {
            *table = next;
        }
        saved
    }
}

fn read_table(path: &Path) -> BTreeMap<String, HelperGrant> {
    let bytes = match read_trusted_bytes(path) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return BTreeMap::new(),
        Err(reason) => {
            eprintln!("cmux-tui: helper grants file not trusted ({reason}); no helper has access");
            return BTreeMap::new();
        }
    };
    let Ok(stored) = serde_json::from_slice::<Stored>(&bytes) else {
        eprintln!("cmux-tui: helper grants file does not parse; no helper has access");
        return BTreeMap::new();
    };
    if stored.v != 1 {
        return BTreeMap::new();
    }
    // An entry this build cannot read (a level a newer build added) gives
    // that helper no access here; the others keep theirs.
    stored
        .helpers
        .into_iter()
        .filter(|(key, _)| valid_subject(key))
        .filter_map(|(key, grant)| Some((key, serde_json::from_value::<HelperGrant>(grant).ok()?)))
        .collect()
}

fn write_table(path: &Path, table: &BTreeMap<String, HelperGrant>) -> std::io::Result<()> {
    let mut helpers = BTreeMap::new();
    for (key, grant) in table {
        helpers.insert(key.clone(), serde_json::to_value(grant).map_err(std::io::Error::other)?);
    }
    let bytes = serde_json::to_vec(&Stored { v: 1, helpers }).map_err(std::io::Error::other)?;
    write_private(path, &bytes)
}

/// A display name as kept: control characters dropped, ends trimmed, at most
/// [`MAX_HELPER_NAME_CHARS`] characters; None when nothing is left.
pub(crate) fn clean_helper_name(name: &str) -> Option<String> {
    let kept: String = name.chars().filter(|character| !character.is_control()).collect();
    let kept: String = kept.trim().chars().take(MAX_HELPER_NAME_CHARS).collect();
    let kept = kept.trim_end();
    (!kept.is_empty()).then(|| kept.to_string())
}

#[cfg(test)]
#[path = "helper_grants_tests.rs"]
mod tests;
