//! Classification of `objects/pack/*.keep` files for a git mirror.

use std::path::{Path, PathBuf};

use super::{process_alive, this_host};

/// What `git fetch` writes in the `.keep` beside a pack until its refs are written.
const FETCH_KEEP: &[u8] = b"fetch-pack ";

/// Parses a `git fetch` lock (`fetch-pack PID on HOST`), returning `(pid, host)`.
pub(super) fn parse_fetch_pack_keep(text: &str) -> Option<(u32, &str)> {
    let mut words = text.split_whitespace();
    let (Some("fetch-pack"), Some(pid), Some("on"), Some(host), None) =
        (words.next(), words.next(), words.next(), words.next(), words.next())
    else {
        return None;
    };
    let pid = pid.parse::<u32>().ok()?;
    Some((pid, host))
}

/// The `objects/pack/pack-*.keep` locks of fetches that ended without writing their refs.
/// `git fetch` indexes the pack it downloaded under a `fetch-pack PID on HOST` lock and drops the
/// lock once the refs are written; a fetch killed in between (the fill's 30-minute bound came
/// during its connectivity walk) leaves the whole, indexed pack locked and no ref reaching it.
/// A lock is stale when its process is gone from this host or it names another host; any other
/// `.keep` (an operator's, git's own) stays.
pub(super) fn stale_fetch_keeps(dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir.join("objects").join("pack")) else { return vec![] };
    let here = this_host();
    entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "keep"))
        .filter(|p| {
            std::fs::read_to_string(p).is_ok_and(|text| keep_is_stale(&text, here.as_deref()))
        })
        .collect()
}

/// Whether a `.keep`'s text is a fetch's lock whose fetch is gone (`stale_fetch_keeps`).
pub(super) fn keep_is_stale(text: &str, here: Option<&str>) -> bool {
    let Some((pid, host)) = parse_fetch_pack_keep(text) else {
        return false;
    };
    match here {
        Some(here) if here == host => !process_alive(pid),
        Some(_) => true,
        None => false,
    }
}

/// The `.keep` files a `git fetch` left on the packs in `dir` (`Mirrors::adopt_cut_fetch_packs`).
pub(super) fn cut_fetch_keeps(dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir.join("objects/pack")) else { return Vec::new() };
    entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "keep"))
        .filter(|p| std::fs::read(p).is_ok_and(|b| b.starts_with(FETCH_KEEP)))
        .collect()
}

/// Whether `dir`'s `objects/pack/` holds any persistent `.keep` file not created by `fetch-pack`
/// (for example, an operator-placed `.keep` pinning a shared alternate base pack).
///
/// `git repack -a -d --write-bitmap-index` implies `--pack-kept-objects`, which rewrites every
/// reachable object from a kept pack into a brand-new full pack while refusing to delete the kept
/// pack, doubling disk usage. When a persistent `.keep` is present, `consolidate` downgrades
/// `Consolidate::Full` to `Consolidate::Geometric` (`repack -d --geometric=2`), which leaves kept
/// packs untouched and consolidates only the unkept increment packs.
pub(super) fn has_persistent_keep(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir.join("objects").join("pack")) else {
        return false;
    };
    entries.flatten().any(|entry| {
        let path = entry.path();
        if path.extension().is_none_or(|x| x != "keep") {
            return false;
        }
        match std::fs::read(&path) {
            Ok(bytes) => std::str::from_utf8(&bytes).ok().and_then(parse_fetch_pack_keep).is_none(),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
            Err(_) => true,
        }
    })
}

pub struct ServeGuard {
    dir: PathBuf,
    serving: std::sync::Arc<std::sync::Mutex<std::collections::HashMap<PathBuf, usize>>>,
}

impl ServeGuard {
    pub(crate) fn new(
        dir: PathBuf,
        serving: std::sync::Arc<std::sync::Mutex<std::collections::HashMap<PathBuf, usize>>>,
    ) -> Self {
        Self { dir, serving }
    }
}

impl Drop for ServeGuard {
    fn drop(&mut self) {
        let mut map = self.serving.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(count) = map.get_mut(&self.dir) {
            if *count <= 1 {
                map.remove(&self.dir);
            } else {
                *count = count.saturating_sub(1);
            }
        }
    }
}
