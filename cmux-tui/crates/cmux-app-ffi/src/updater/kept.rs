//! The kept versions' folder (CmuxNextUpdater's `KeptVersionStore`): `<root>/<build>/<App>.app`,
//! the builds a rollback goes back to. Ops (`call`):
//!
//! - `kept.newest_first` `{builds: [build]}` → the indexes of `builds`, newest build first
//!   (Foundation's numeric compare; ties keep their order).
//! - `kept.prune` `{kept: [{build, keptAt?}], limit, keeping?}` → the indexes of the kept builds a
//!   prune to `limit` removes: it keeps the `limit` kept most recently, `keeping` (the build just
//!   kept) always among them; a build with no `keptAt` counts as kept long ago, newest build first.
//! - `kept.sweep` `{root}` → the builds removed: every folder under `root` (not a dot name) with no
//!   app in it, which a keep or a swap cut short left behind. Blocking: reads and removes folders.

use super::rollback::is_newer;
use super::{OpError, de};
use serde::Deserialize;
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};

pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    #[derive(Deserialize)]
    struct Builds {
        builds: Vec<String>,
    }
    #[derive(Deserialize)]
    struct Root {
        root: PathBuf,
    }
    match op {
        "kept.newest_first" => {
            let Builds { builds } = de(request)?;
            Ok(json!(newest_first(&builds)))
        }
        "kept.prune" => Ok(json!(prune(&de(request)?))),
        "kept.sweep" => {
            let Root { root } = de(request)?;
            Ok(json!(sweep(&root)))
        }
        _ => Err(OpError::Unknown),
    }
}

fn by_build(a: &str, b: &str) -> Ordering {
    if is_newer(a, b) {
        Ordering::Less
    } else if is_newer(b, a) {
        Ordering::Greater
    } else {
        Ordering::Equal
    }
}

/// The indexes of `builds`, newest first.
pub fn newest_first(builds: &[String]) -> Vec<usize> {
    let mut order: Vec<usize> = (0..builds.len()).collect();
    order.sort_by(|&a, &b| by_build(&builds[a], &builds[b]));
    order
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Kept {
    pub build: String,
    /// When it was kept, in seconds since 1970.
    #[serde(default)]
    pub kept_at: Option<f64>,
}

#[derive(Debug, Deserialize)]
pub struct PruneRequest {
    pub kept: Vec<Kept>,
    pub limit: i64,
    #[serde(default)]
    pub keeping: Option<String>,
}

/// The indexes a prune removes, most recently kept first.
pub fn prune(r: &PruneRequest) -> Vec<usize> {
    let keeping = r.keeping.as_deref();
    let mut order: Vec<usize> = (0..r.kept.len()).collect();
    order.sort_by(|&a, &b| {
        let (a, b) = (&r.kept[a], &r.kept[b]);
        let (x, y) = (keeping == Some(a.build.as_str()), keeping == Some(b.build.as_str()));
        if x != y {
            return if x { Ordering::Less } else { Ordering::Greater };
        }
        let (x, y) =
            (a.kept_at.unwrap_or(f64::NEG_INFINITY), b.kept_at.unwrap_or(f64::NEG_INFINITY));
        match y.partial_cmp(&x) {
            Some(Ordering::Equal) | None => by_build(&a.build, &b.build),
            Some(other) => other,
        }
    });
    let limit = usize::try_from(r.limit.max(0)).unwrap_or(0);
    order.into_iter().skip(limit).collect()
}

/// Whether `name` is an app bundle a kept build's folder holds (not a `.partial` clone).
fn is_app(name: &str) -> bool {
    name.ends_with(".app") && !name.starts_with('.')
}

/// Removes every build folder under `root` with no app in it; the builds removed. A name that is
/// not a folder holds no app, so it goes too (as the Swift sweep did).
pub fn sweep(root: &Path) -> Vec<String> {
    let Ok(entries) = fs::read_dir(root) else { return Vec::new() };
    let mut removed = Vec::new();
    for entry in entries.flatten() {
        let build = entry.file_name().to_string_lossy().into_owned();
        if build.starts_with('.') {
            continue;
        }
        let folder = entry.path();
        let holds_app = fs::read_dir(&folder)
            .is_ok_and(|inside| inside.flatten().any(|e| is_app(&e.file_name().to_string_lossy())));
        if holds_app {
            continue;
        }
        let gone = match fs::symlink_metadata(&folder) {
            Ok(meta) if meta.is_dir() => fs::remove_dir_all(&folder).is_ok(),
            Ok(_) => fs::remove_file(&folder).is_ok(),
            Err(_) => false,
        };
        if gone {
            removed.push(build);
        }
    }
    removed
}

#[cfg(test)]
#[path = "kept_tests.rs"]
mod tests;
