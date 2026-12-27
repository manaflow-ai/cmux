//! Applying a plan's file items: every target file a write changes is first
//! copied into `<import dir>/backups/<stamp>-from-<source key>/` (with its
//! relative path), then written atomically. Differing values are replaced
//! only with [`Options::replace`]. The source is never written.

use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::Value;

use crate::plan::{Action, Item, Plan, Write};
use crate::settings;

/// How to apply.
#[derive(Clone, Copy, Debug, Default)]
pub struct Options {
    /// Also replace what this build has with another value (the person
    /// confirmed). Off: only what this build lacks is added.
    pub replace: bool,
}

/// What applying did.
#[derive(Clone, Debug, Default, Serialize)]
pub struct Report {
    /// Files written (targets).
    pub written: Vec<PathBuf>,
    /// Items left alone because they differ and `replace` was off.
    pub kept: Vec<String>,
    /// Items that failed, with why.
    pub failed: Vec<(String, String)>,
    /// The backup folder (only when something was backed up).
    pub backup: Option<PathBuf>,
}

/// `path` written atomically (a temp file beside it, then a rename); its
/// folder is made 0700 when missing.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = path.parent().ok_or_else(|| format!("{}: no folder", path.display()))?;
    if !parent.exists() {
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
    }
    let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let temp = parent.join(format!(".{name}.import-{}", std::process::id()));
    std::fs::write(&temp, bytes).map_err(|error| format!("{}: {error}", temp.display()))?;
    if let Ok(meta) = std::fs::metadata(path) {
        let _ = std::fs::set_permissions(&temp, meta.permissions());
    }
    std::fs::rename(&temp, path).map_err(|error| {
        let _ = std::fs::remove_file(&temp);
        format!("{}: {error}", path.display())
    })
}

/// A UTC stamp `YYYYMMDD-HHMMSS` of `ms` since 1970.
pub fn stamp(ms: u64) -> String {
    let secs = ms / 1000;
    let (days, rest) = (secs / 86_400, secs % 86_400);
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days as i64 + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}{month:02}{day:02}-{:02}{:02}{:02}", rest / 3600, rest % 3600 / 60, rest % 60)
}

/// The bytes `item` writes to its target (`None`: nothing to write).
pub fn render(item: &Item, options: Options) -> Result<Option<Vec<u8>>, String> {
    if !item.changes(options.replace) {
        return Ok(None);
    }
    let source = item.source.as_deref().ok_or("no source")?;
    let read =
        |path: &Path| std::fs::read(path).map_err(|error| format!("{}: {error}", path.display()));
    let target_text = || -> Result<String, String> {
        match item.target.as_deref().map(std::fs::read_to_string) {
            Some(Ok(text)) => Ok(text),
            Some(Err(error)) if error.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
            Some(Err(error)) => Err(error.to_string()),
            None => Err("no target".into()),
        }
    };
    Ok(Some(match &item.write {
        Write::None => return Ok(None),
        Write::CopyFile => read(source)?,
        Write::Text(text) => text.clone().into_bytes(),
        Write::CopyDisabled => {
            let bytes = read(source)?;
            let mut value: Value =
                serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
            if let Some(object) = value.as_object_mut() {
                object.insert("enabled".into(), Value::Bool(false));
            }
            let mut text = serde_json::to_vec_pretty(&value).map_err(|error| error.to_string())?;
            text.push(b'\n');
            text
        }
        Write::Members { add, replace } => {
            let mut members = add.clone();
            if options.replace {
                members.extend(replace.iter().cloned());
            }
            settings::set_members(target_text()?, &members)?.into_bytes()
        }
        Write::Entries { add, replace } => {
            let replace: &[(usize, Value)] = if options.replace { replace } else { &[] };
            settings::set_entries(target_text()?, add, replace)?.into_bytes()
        }
    }))
}

/// Applies `plan`'s items: backs up each target it changes, then writes it.
/// `backups` is the folder this run's backups go in (made on first use).
pub fn apply(plan: &Plan, options: Options, backups: &Path) -> Report {
    let mut report = Report::default();
    for item in &plan.items {
        let label = format!("{}:{}", item.category.id(), item.id);
        if matches!(item.action, Action::Differs) && !options.replace {
            report.kept.push(label);
            continue;
        }
        if item.action == Action::Merge && !options.replace && !item.differing.is_empty() {
            report.kept.push(format!("{label} ({} differing)", item.differing.len()));
        }
        let bytes = match render(item, options) {
            Ok(Some(bytes)) => bytes,
            Ok(None) => continue,
            Err(error) => {
                report.failed.push((label, error));
                continue;
            }
        };
        let Some(target) = item.target.as_deref() else { continue };
        if target.exists() {
            let relative = format!("{}/{}", item.category.id(), item.id.trim_start_matches('/'));
            let copy = backups.join(relative);
            let backed = std::fs::read(target)
                .map_err(|error| error.to_string())
                .and_then(|old| write_atomic(&copy, &old));
            if let Err(error) = backed {
                report.failed.push((label, format!("backup failed, not written: {error}")));
                continue;
            }
            report.backup = Some(backups.to_path_buf());
        }
        match write_atomic(target, &bytes) {
            Ok(()) => report.written.push(target.to_path_buf()),
            Err(error) => report.failed.push((label, error)),
        }
    }
    report
}

#[cfg(test)]
#[path = "apply_tests.rs"]
mod tests;
