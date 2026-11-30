//! The records `serve` keeps on this Mac for Bring Back: which folder each projection is, and
//! which of a folder's projections Bring Back takes.

use std::path::{Path, PathBuf};

use anyhow::Context as _;
use serde::{Deserialize, Serialize};

/// What `serve` keeps for Bring Back: which folder a projection is, and its manifest beside it
/// (`<name>.manifest`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Recorded {
    pub name: String,
    pub remote: String,
    pub local: PathBuf,
}

pub(super) fn records_dir() -> anyhow::Result<PathBuf> {
    cmux_tui_core::platform::workspace_state_dir()
        .map(|dir| dir.join("link-sync").join("projections"))
        .context("this Mac has no state folder")
}

/// Keeps projection `name`'s manifest (`encoded`) and folders for Bring Back.
pub(crate) fn record(name: &str, remote: &str, local: &Path, encoded: &[u8]) -> anyhow::Result<()> {
    let dir = records_dir()?;
    std::fs::create_dir_all(&dir)?;
    let manifest = dir.join(format!("{name}.manifest"));
    let temp = dir.join(format!(".{name}.manifest.{}", std::process::id()));
    std::fs::write(&temp, encoded)?;
    std::fs::rename(&temp, &manifest)?;
    let recorded =
        Recorded { name: name.to_owned(), remote: remote.to_owned(), local: local.to_path_buf() };
    std::fs::write(dir.join(format!("{name}.json")), serde_json::to_vec(&recorded)?)?;
    Ok(())
}

/// The projection recorded for `local` at `remote`, when that folder is projected. Each move
/// names its own projection (`project::move_key`), and a move whose Bring Back never ran (its
/// machine deleted mid-move) leaves its record here, so one folder can have several: the one
/// this Mac's server for the folder serves now wins, else the newest. Taking whichever the
/// folder listing gave first sent every later Bring Back of that folder to a projection the new
/// machine never had ("no projection chat-move-… here"; cloud-session-move-to-local-production,
/// 11-30, 20 runs in a row).
pub(crate) fn recorded(local: &Path, remote: &str) -> Option<Recorded> {
    let serving = super::project::projected_at(remote)
        .filter(|on| std::fs::canonicalize(local).is_ok_and(|local| local == on.local))
        .map(|on| super::project::chat_name(&on.chat));
    let dir = records_dir().ok()?;
    let mut found: Vec<Recorded> = records_at(local, remote).ok()?.collect();
    found.sort_by_key(|record| {
        std::fs::metadata(dir.join(format!("{}.json", record.name)))
            .and_then(|meta| meta.modified())
            .ok()
    });
    pick(found, serving.as_deref())
}

/// Of one folder's RECORDS, oldest first: the one named SERVING, else the newest.
pub(super) fn pick(records: Vec<Recorded>, serving: Option<&str>) -> Option<Recorded> {
    if let Some(serving) = serving
        && let Some(record) = records.iter().find(|record| record.name == serving)
    {
        return Some(record.clone());
    }
    records.into_iter().next_back()
}

/// Every projection recorded on this Mac (none when it has no records).
pub(crate) fn all_records() -> Vec<Recorded> {
    let Ok(entries) = records_dir().and_then(|dir| Ok(std::fs::read_dir(dir)?)) else {
        return Vec::new();
    };
    entries
        .filter_map(|entry| {
            let path = entry.ok()?.path();
            if path.extension()? != "json" {
                return None;
            }
            serde_json::from_slice(&std::fs::read(path).ok()?).ok()
        })
        .collect()
}

pub(super) fn records_at(local: &Path, remote: &str) -> anyhow::Result<impl Iterator<Item = Recorded>> {
    let local = std::fs::canonicalize(local)?;
    let remote = remote.trim_end_matches('/').to_owned();
    let entries = std::fs::read_dir(records_dir()?)?;
    Ok(entries.filter_map(move |entry| {
        let path = entry.ok()?.path();
        if path.extension()? != "json" {
            return None;
        }
        let found: Recorded = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
        (found.remote.trim_end_matches('/') == remote && found.local == local).then_some(found)
    }))
}

/// A notification recipient is a session ID. A projection is named by its start key or by
/// the caller of `serve --name`. Only an explicit projection name can disambiguate shared paths.
pub(super) fn detach_record(
    records: impl Iterator<Item = Recorded>,
    name: Option<&str>,
) -> anyhow::Result<Recorded> {
    let mut matches = records.filter(|record| name.is_none_or(|name| name == record.name));
    let record = matches.next().context("no matching projection record")?;
    anyhow::ensure!(
        matches.next().is_none(),
        "several projections use this folder; pass --name with the projection to detach"
    );
    Ok(record)
}

pub(super) fn forget(name: &str) {
    if let Ok(dir) = records_dir() {
        let _ = std::fs::remove_file(dir.join(format!("{name}.manifest")));
        let _ = std::fs::remove_file(dir.join(format!("{name}.json")));
    }
}
