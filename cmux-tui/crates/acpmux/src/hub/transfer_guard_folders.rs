//! Where another machine's chat may work: the folder rules of `transfer_guard.rs`.

use super::*;

/// `path` as it would be spelled once made: its nearest folder that is there, spelled, then the
/// parts not made yet. None when it has a part that is no plain name.
pub(super) async fn spelled_ahead(path: &Path) -> Option<PathBuf> {
    let plain = |c| matches!(c, std::path::Component::RootDir | std::path::Component::Normal(_));
    if !path.is_absolute() || !path.components().all(plain) {
        return None;
    }
    for there in path.ancestors() {
        // A link to nothing counts as there: `mkdir` would follow it.
        if std::fs::symlink_metadata(there).is_ok() {
            let rest = path.strip_prefix(there).ok()?;
            let base = spelled(there).await?;
            return Some(if rest.as_os_str().is_empty() { base } else { base.join(rest) });
        }
    }
    None
}

/// This daemon's home folder and the agent stores no root may hold, as the filesystem spells them.
pub(super) async fn home_and_stores() -> Result<(PathBuf, Vec<PathBuf>), RpcError> {
    let home = match dirs::home_dir() {
        Some(h) => {
            let spelling = spelled(&h).await;
            spelling.unwrap_or(h)
        }
        None => return Err(guard_error("guard", "this daemon has no home folder")),
    };
    let mut stores = Vec::new();
    for store in [home.join(".claude"), home.join(".codex"), crate::config::home()] {
        let spelling = spelled(&store).await;
        stores.push(spelling.unwrap_or(store));
    }
    Ok((home, stores))
}

/// `path` resolved and spelled as the filesystem stores it (`remote_guard.rs`).
pub(super) async fn spelled(path: &Path) -> Option<PathBuf> {
    crate::server::remote_guard::fs_spelling(&path.to_string_lossy()).await
}

pub(super) async fn checked_root(
    s: &str,
    home: &Path,
    stores: &[PathBuf],
) -> Result<PathBuf, &'static str> {
    if !Path::new(s).is_absolute() {
        return Err("is not absolute");
    }
    let root = spelled(Path::new(s)).await.ok_or("does not exist")?;
    if !root.is_dir() {
        return Err("is not a folder");
    }
    if !root.starts_with(home) {
        return Err("is not under the home folder");
    }
    checked_folder(&root, home, stores)?;
    Ok(root)
}

/// Whether another machine's chat may work in `root` (spelled), wherever it is: not the home
/// folder, a hidden folder of it or `~/Library`, whose files other programs run or read their
/// settings from, nor a folder that holds an agent's store.
pub(super) fn checked_folder(
    root: &Path,
    home: &Path,
    stores: &[PathBuf],
) -> Result<(), &'static str> {
    if let Ok(rel) = root.strip_prefix(home) {
        let first = rel.components().next().ok_or("is the home folder")?;
        let first = first.as_os_str().to_string_lossy();
        if first.starts_with('.') {
            return Err("is in a hidden folder of the home folder");
        }
        if first == "Library" {
            return Err("is in the Library folder of the home folder");
        }
    }
    if stores.iter().any(|s| s.starts_with(root)) || home.starts_with(root) {
        return Err("holds the home folder, an agent's store or acpmux's home");
    }
    Ok(())
}
