//! Bounded metadata-validated LRU cache for immutable cold-segment indexes.

use super::*;

#[derive(Clone, Copy, PartialEq, Eq)]
struct IndexStamp {
    len: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    #[cfg(unix)]
    ctime: i64,
    #[cfg(unix)]
    ctime_nsec: i64,
}

impl IndexStamp {
    fn of(meta: &std::fs::Metadata) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            Self {
                len: meta.len(),
                modified: meta.modified().ok(),
                dev: meta.dev(),
                ino: meta.ino(),
                ctime: meta.ctime(),
                ctime_nsec: meta.ctime_nsec(),
            }
        }
        #[cfg(not(unix))]
        {
            Self { len: meta.len(), modified: meta.modified().ok() }
        }
    }
}

const INDEX_CACHE_CAP: usize = 64;

static INDEX_CACHE: std::sync::Mutex<
    std::collections::VecDeque<(PathBuf, IndexStamp, std::sync::Arc<Index>)>,
> = std::sync::Mutex::new(std::collections::VecDeque::new());

/// Like [`read_index`], cached across sequential chunk reads of an immutable cold segment.
/// Validated against `(dev, ino, len, modified, ctime)` via `home_fs::symlink_metadata` so a
/// rewritten, warmed, or corrupted `.cold.idx` immediately misses and re-parses.
pub(crate) fn read_index_cached(session: &Path, index: u32) -> Result<std::sync::Arc<Index>> {
    let path = idx_path(session, index);
    let meta = match crate::home_fs::symlink_metadata(&path) {
        Ok(m) if !m.file_type().is_symlink() && m.is_file() => m,
        _ => return read_index(session, index).map(std::sync::Arc::new),
    };
    let stamp = IndexStamp::of(&meta);
    if let Ok(mut cache) = INDEX_CACHE.lock()
        && let Some(pos) = cache.iter().position(|(p, _, _)| *p == path)
    {
        if cache.get(pos).is_some_and(|(_, s, _)| *s == stamp) {
            if let Some(entry) = cache.remove(pos) {
                let doc = std::sync::Arc::clone(&entry.2);
                cache.push_back(entry);
                return Ok(doc);
            }
        } else {
            cache.remove(pos);
        }
    }
    let doc = std::sync::Arc::new(read_index(session, index)?);
    if let Ok(mut cache) = INDEX_CACHE.lock() {
        cache.retain(|(p, _, _)| *p != path);
        if cache.len() >= INDEX_CACHE_CAP {
            cache.pop_front();
        }
        cache.push_back((path, stamp, std::sync::Arc::clone(&doc)));
    }
    Ok(doc)
}
