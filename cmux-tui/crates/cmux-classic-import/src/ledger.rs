//! The version-stamped record of the classic migration, and its folder
//! (`Application Support/cmux-next/<bundle id>/classic-migration`): the
//! ledger and backup copies of the classic files a run read.
//!
//! The ledger is the only marker: classic's files are never written. Each
//! workspace is recorded before it is made, again once made and once done,
//! so a run cut off midway resumes without duplicates. A ledger with a newer
//! schema than this build knows stops automatic runs rather than guess. Its
//! JSON is the one earlier builds wrote, so either build reads the other's.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::source::Source;

/// The schema this build writes.
pub const CURRENT_SCHEMA: i64 = 1;
/// How many backup folders are kept, newest first.
pub const KEPT_BACKUPS: usize = 5;

/// Where a run is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum State {
    /// A run started and has not finished (the app quit or crashed midway).
    #[serde(rename = "inProgress")]
    InProgress,
    /// The last run finished.
    #[serde(rename = "completed")]
    Completed,
}

/// One classic workspace's progress.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Stage {
    /// Being made; its cmux NEXT workspace may exist already.
    Pending,
    /// Its cmux NEXT workspace exists; its layout may be partial.
    Created,
    /// Fully made.
    Done,
    /// Never comes over (a Cloud VM workspace); `reason` says why.
    Skipped,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub stage: Stage,
    /// The cmux NEXT workspace made for it. Named before it is made, so a run
    /// cut off in between leaves none that nobody knows.
    #[serde(rename = "nextWorkspace", default, skip_serializing_if = "Option::is_none")]
    pub next_workspace: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl Entry {
    pub fn new(stage: Stage, next_workspace: Option<&str>, reason: Option<&str>) -> Self {
        Self {
            stage,
            next_workspace: next_workspace.map(str::to_string),
            reason: reason.map(str::to_string),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Ledger {
    pub schema: i64,
    pub state: State,
    /// The classic save the last run read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<Source>,
    /// Metadata observed before an accepted import that finished.
    #[serde(rename = "observedClassicFiles", default, skip_serializing_if = "Option::is_none")]
    pub observed_classic_files: Option<String>,
    /// First contact beside an existing NEXT tree suppresses a launch prompt without claiming an import.
    #[serde(rename = "baselineClassicFiles", default, skip_serializing_if = "Option::is_none")]
    pub baseline_classic_files: Option<String>,
    /// Progress by classic workspace key.
    pub workspaces: BTreeMap<String, Entry>,
    /// cmux NEXT group id by classic group id.
    pub groups: BTreeMap<String, String>,
    /// How many runs started (first migration, resumes and merges).
    pub runs: i64,
    /// The cmux NEXT version that wrote it last.
    #[serde(rename = "appVersion", default, skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
    #[serde(rename = "updatedAt")]
    pub updated_at: f64,
    /// When the person cancelled the launch's import preview (seconds since
    /// 1970): later launches stop asking; a manual run still imports, and a
    /// run that begins or finishes clears it.
    #[serde(rename = "declinedAt", default, skip_serializing_if = "Option::is_none")]
    pub declined_at: Option<f64>,
}

impl Default for Ledger {
    fn default() -> Self {
        Self::new(State::InProgress)
    }
}

impl Ledger {
    pub fn new(state: State) -> Self {
        Self {
            schema: CURRENT_SCHEMA,
            state,
            source: None,
            observed_classic_files: None,
            baseline_classic_files: None,
            workspaces: BTreeMap::new(),
            groups: BTreeMap::new(),
            runs: 0,
            app_version: None,
            updated_at: 0.0,
            declined_at: None,
        }
    }
}

/// What the ledger file held.
#[derive(Debug, Clone, PartialEq)]
// One `Load` exists per ledger read and is matched at once, never stored in
// bulk, so the inline ledger costs nothing a `Box` would save.
#[allow(clippy::large_enum_variant)]
pub enum Load {
    /// No run happened on this Mac for this build's channel.
    None,
    Ledger(Ledger),
    /// A newer schema's ledger; it is left as it is.
    Newer(i64),
    /// A ledger that does not decode; it was moved aside. Until a run
    /// writes a new ledger (a manual import), or the person restores or
    /// removes the copy moved aside, every later load says the same, so a
    /// later launch never takes the damaged ledger for a first run and makes
    /// every workspace again.
    Unreadable,
    /// A ledger that is there but could not be read (permissions, I/O); it
    /// is left as it is and nothing runs, so its runs are never recorded over.
    Failed(String),
}

impl Load {
    /// The ledger, if one was read.
    pub fn ledger(&self) -> Option<Ledger> {
        match self {
            Load::Ledger(ledger) => Some(ledger.clone()),
            _ => None,
        }
    }

    pub fn name(&self) -> &'static str {
        match self {
            Load::None => "none",
            Load::Ledger(_) => "ledger",
            Load::Newer(_) => "newer",
            Load::Unreadable => "unreadable",
            Load::Failed(_) => "failed",
        }
    }
}

/// The migration's own folder. Classic's files are only ever read and
/// copied into it. Writes are atomic, so a crash leaves the old ledger or
/// the new one.
#[derive(Debug, Clone)]
pub struct Folder {
    pub directory: PathBuf,
}

impl Folder {
    pub fn new(directory: PathBuf) -> Self {
        Self { directory }
    }

    pub fn ledger_path(&self) -> PathBuf {
        self.directory.join("ledger.json")
    }

    pub fn backups_path(&self) -> PathBuf {
        self.directory.join("backups")
    }

    /// The ledger, if any. One that does not decode is moved aside as
    /// `ledger.unreadable-<ms>.json`, which keeps the load
    /// [`Load::Unreadable`] while no new ledger is written; a newer schema's
    /// is left alone.
    pub fn load(&self) -> Load {
        let data = match std::fs::read(self.ledger_path()) {
            Ok(data) => data,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return if self.unreadable_copies().is_empty() {
                    Load::None
                } else {
                    Load::Unreadable
                };
            }
            Err(error) => return Load::Failed(error.to_string()),
        };
        let schema = serde_json::from_slice::<serde_json::Value>(&data)
            .ok()
            .and_then(|value| value.get("schema").and_then(serde_json::Value::as_i64));
        if let Some(schema) = schema.filter(|schema| *schema > CURRENT_SCHEMA) {
            return Load::Newer(schema);
        }
        if let Ok(ledger) = serde_json::from_slice::<Ledger>(&data) {
            return Load::Ledger(ledger);
        }
        let millis = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        let aside = self.directory.join(format!("ledger.unreadable-{millis}.json"));
        let _ = std::fs::rename(self.ledger_path(), aside);
        Load::Unreadable
    }

    /// The damaged ledgers moved aside (`ledger.unreadable-<ms>.json`).
    pub fn unreadable_copies(&self) -> Vec<PathBuf> {
        std::fs::read_dir(&self.directory)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|entry| {
                entry.file_name().to_str().is_some_and(|name| {
                    name.starts_with("ledger.unreadable-") && name.ends_with(".json")
                })
            })
            .map(|entry| entry.path())
            .collect()
    }

    /// Writes `ledger` atomically.
    pub fn save(&self, ledger: &Ledger) -> std::io::Result<()> {
        std::fs::create_dir_all(&self.directory)?;
        let mut data = serde_json::to_vec_pretty(&serde_json::to_value(ledger)?)?;
        data.push(b'\n');
        let temporary = self.directory.join(format!(".ledger.{}.tmp", std::process::id()));
        std::fs::write(&temporary, &data)?;
        std::fs::rename(&temporary, self.ledger_path()).inspect_err(|_| {
            let _ = std::fs::remove_file(&temporary);
        })
    }

    /// Copies the `files` that exist into a new `backups/<stamp>` folder and
    /// returns it; none when none exists. Folders beyond [`KEPT_BACKUPS`]
    /// are removed, oldest first (only the migration's own copies).
    pub fn backup(&self, files: &[PathBuf], stamp: &str) -> std::io::Result<Option<PathBuf>> {
        match self.stage(files, stamp)? {
            Some(staged) => self.keep(&staged, stamp).map(Some),
            None => Ok(None),
        }
    }

    /// Copies the `files` that exist into a hidden `backups/.staging-<name>`
    /// folder, which neither counts as a backup nor is read as one until
    /// [`Folder::keep`] names it; none when none exists. A caller copies
    /// big files here with no lock held, then keeps them only when its step
    /// really runs (a replayed step removes the staged copy instead).
    pub fn stage(&self, files: &[PathBuf], name: &str) -> std::io::Result<Option<PathBuf>> {
        let existing: Vec<&PathBuf> = files.iter().filter(|file| file.is_file()).collect();
        if existing.is_empty() {
            return Ok(None);
        }
        let folder = self.backups_path().join(format!(".staging-{}", one_folder(name)?));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder)?;
        for file in existing {
            let Some(file_name) = file.file_name() else { continue };
            std::fs::copy(file, folder.join(file_name))
                .inspect_err(|_| drop(std::fs::remove_dir_all(&folder)))?;
        }
        Ok(Some(folder))
    }

    /// Names the `staged` copies `backups/<stamp>` and removes the folders
    /// beyond [`KEPT_BACKUPS`], oldest first (only the migration's own copies).
    pub fn keep(&self, staged: &Path, stamp: &str) -> std::io::Result<PathBuf> {
        let folder = self.backups_path().join(one_folder(stamp)?);
        if folder.exists() {
            let _ = std::fs::remove_dir_all(staged);
        } else {
            std::fs::rename(staged, &folder)?;
        }
        let mut all: Vec<String> = self.backup_folders();
        all.sort_by(|a, b| b.cmp(a));
        for old in all.iter().skip(KEPT_BACKUPS) {
            let _ = std::fs::remove_dir_all(self.backups_path().join(old));
        }
        Ok(folder)
    }

    /// The kept backup folders' names (staged copies left out).
    pub fn backup_folders(&self) -> Vec<String> {
        std::fs::read_dir(self.backups_path())
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| entry.file_name().into_string().ok())
            .filter(|name| !name.starts_with('.'))
            .collect()
    }
}

/// `name` when it is one plain folder name.
fn one_folder(name: &str) -> std::io::Result<&str> {
    if name.is_empty() || name.contains('/') || name.starts_with('.') {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "a backup stamp is one folder name",
        ));
    }
    Ok(name)
}

/// A backup folder's name: the UTC time (`20261108T101500Z`) and `suffix`,
/// so folders sort by time and two runs in one second do not share one.
pub fn backup_stamp(seconds_since_1970: i64, suffix: &str) -> String {
    let days = seconds_since_1970.div_euclid(86_400);
    let second = seconds_since_1970.rem_euclid(86_400);
    // Civil date from days since 1970 (Howard Hinnant's algorithm).
    let z = days.saturating_add(719_468);
    let era = z.div_euclid(146_097);
    let doe = z.saturating_sub(era.saturating_mul(146_097));
    let yoe = doe
        .saturating_sub(doe.checked_div(1_460).unwrap_or(0))
        .saturating_add(doe.checked_div(36_524).unwrap_or(0))
        .saturating_sub(doe.checked_div(146_096).unwrap_or(0))
        .checked_div(365)
        .unwrap_or(0);
    let doy = doe.saturating_sub(
        365i64
            .saturating_mul(yoe)
            .saturating_add(yoe.checked_div(4).unwrap_or(0))
            .saturating_sub(yoe.checked_div(100).unwrap_or(0)),
    );
    let mp = 5i64.saturating_mul(doy).saturating_add(2).checked_div(153).unwrap_or(0);
    let day = doy
        .saturating_sub(153i64.saturating_mul(mp).saturating_add(2).checked_div(5).unwrap_or(0))
        .saturating_add(1);
    let month = if mp < 10 { mp.saturating_add(3) } else { mp.saturating_sub(9) };
    let year = yoe.saturating_add(era.saturating_mul(400)).saturating_add(i64::from(month <= 2));
    format!(
        "{year:04}{month:02}{day:02}T{:02}{:02}{:02}Z-{suffix}",
        second / 3_600,
        second % 3_600 / 60,
        second % 60
    )
}

/// `Application Support/cmux-next/<bundle id>/classic-migration` under
/// `home`'s Application Support. None for a bundle id that is not a plain
/// reverse-DNS name, so a caller can only ever name one folder of this kind.
pub fn default_directory(home: &Path, bundle_id: &str) -> Option<PathBuf> {
    directory_in(&home.join("Library/Application Support"), bundle_id)
}

/// [`default_directory`] under the Application Support folder `support` (a cmux DEV build's own stand-in for
/// classic's, `CMUX_NEXT_CLASSIC_IMPORT_DIR`).
pub fn directory_in(support: &Path, bundle_id: &str) -> Option<PathBuf> {
    let plain = !bundle_id.is_empty()
        && bundle_id.len() <= 255
        && !bundle_id.starts_with('.')
        && !bundle_id.contains("..")
        && bundle_id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'));
    plain.then(|| support.join("cmux-next").join(bundle_id).join("classic-migration"))
}

#[cfg(test)]
#[path = "ledger_tests.rs"]
mod tests;
