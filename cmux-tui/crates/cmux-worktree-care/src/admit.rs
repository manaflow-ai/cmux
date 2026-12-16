//! Admission accounting for worktrees in a mounted volume.
//!
//! A reservation covers the worktree's possible growth, while `used_bytes`
//! records the last observed size. The ledger is append-only so a torn write
//! cannot erase the last known reservation.

use serde::{Deserialize, Serialize};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

const FILE: &str = "worktree-admissions.jsonl";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reservation {
    pub id: String,
    pub path: String,
    pub budget_bytes: u64,
    pub used_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admission {
    Admitted { available_bytes: u64 },
    Refused { available_bytes: u64 },
}

#[derive(Debug, Clone)]
pub struct Ledger {
    path: PathBuf,
}

impl Ledger {
    pub fn in_dir(dir: &Path) -> Self {
        Self { path: dir.join(FILE) }
    }

    pub fn rows(&self) -> Vec<Reservation> {
        std::fs::read_to_string(&self.path)
            .unwrap_or_default()
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    }

    pub fn append(&self, rows: &[Reservation]) -> Result<(), String> {
        if rows.is_empty() {
            return Ok(());
        }
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .map_err(|e| e.to_string())?;
        for row in rows {
            serde_json::to_writer(&mut file, row).map_err(|e| e.to_string())?;
            file.write_all(b"\n").map_err(|e| e.to_string())?;
        }
        file.sync_data().map_err(|e| e.to_string())
    }

    /// Reserve `budget_bytes` from `free_bytes`, keeping `headroom_bytes` free.
    /// An existing id replaces its old reservation instead of counting twice.
    pub fn admit(
        &self,
        id: &str,
        path: &Path,
        budget_bytes: u64,
        free_bytes: u64,
        headroom_bytes: u64,
    ) -> Admission {
        let rows = self.rows();
        let reserved = rows
            .iter()
            .filter(|row| row.id != id)
            .map(|row| row.budget_bytes.saturating_sub(row.used_bytes))
            .sum::<u64>();
        let available = free_bytes.saturating_sub(headroom_bytes).saturating_sub(reserved);
        if available < budget_bytes {
            return Admission::Refused { available_bytes: available };
        }
        let row = Reservation {
            id: id.to_owned(),
            path: path.to_string_lossy().into_owned(),
            budget_bytes,
            used_bytes: 0,
        };
        let _ = self.append(&[row]);
        Admission::Admitted { available_bytes: available - budget_bytes }
    }

    pub fn update_used(&self, id: &str, used_bytes: u64) -> Result<(), String> {
        let Some(mut row) = self.rows().into_iter().rev().find(|row| row.id == id) else {
            return Err("unknown worktree reservation".into());
        };
        row.used_bytes = used_bytes.min(row.budget_bytes);
        self.append(&[row])
    }
}

impl From<io::Error> for Admission {
    fn from(_: io::Error) -> Self {
        Admission::Refused { available_bytes: 0 }
    }
}

#[cfg(test)]
#[path = "admit_tests.rs"]
mod tests;
