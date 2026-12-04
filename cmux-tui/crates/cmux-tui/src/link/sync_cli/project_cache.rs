//! Shared, single-flight on-disk projection cache (`<state>/link-sync/projection-cache/`).
//!
//! Building the full manifest and flat disk catalog for a large folder (e.g. a workspace holding
//! 100+ checkouts) dominates Cloud chat folder sync: walking millions of entries and external
//! sorting takes minutes locally while uploading and mounting the 38 MiB snapshot on the VM takes
//! only ~4 s. Worse, starting two chats concurrently used to run competing multi-million-entry
//! walks on the same disk.
//!
//! This cache stores each folder's latest built [`Snapshot`], flat [`Catalog`], [`BaseStage`], and
//! `hot_newest` list in an immutable generation directory under `projection-cache/<hash>/` guarded
//! by a per-folder single-flight `build.lock`:
//! - Concurrent chats on the same folder serialize on `build.lock` so only one walk runs, and
//!   waiters immediately load the freshly built cache in milliseconds.
//! - Composer pre-warming (`cmux link project prewarm FOLDER`) populates the exact same cache while
//!   the person is still on the composer or typing, so Send extends in seconds instead of minutes.
//! - File bytes are still read live from disk through [`Catalog`] (`pread` + `RESTATED` on edit),
//!   and cache validity checks root directory mtime, top-level entry hash (guaranteeing `extend` is
//!   always a superset of `head_dirs`), git HEAD/index/refs metadata, and an adaptive TTL.

use std::fs::File;
use std::io::Write as _;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::Context as _;
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use super::super::local;
use super::base::BaseStage;
use super::build::{self, BuiltProjection};
use super::catalog::{Catalog, CatalogMeta};
use super::snapshot::Snapshot;
use super::{CarryFiles, mtime_ns, projection_carry};

const CACHE_VERSION: u32 = 1;
const CACHE_ENV: &str = "CMUX_PROJECT_CACHE";
/// Fast folders (under 5 s to build) stay fresh for 60 s: covers composer prewarm -> Send while
/// picking up structural changes quickly.
const FAST_TTL: Duration = Duration::from_secs(60);
/// Slow multi-second folders (e.g. parent workspaces of dozens of checkouts) stay fresh for 10 min
/// as long as root entries, root mtime, and git state have not changed.
const SLOW_TTL: Duration = Duration::from_secs(10 * 60);
/// Build-time threshold separating fast and slow cache TTLs.
const SLOW_BUILD_MS: u64 = 5_000;
/// Minimum build time before a live `serve_head` miss automatically persists a cache generation.
/// Fast folders (< 1 s) walk in milliseconds and don't benefit from writing disk cache files on
/// every miss; explicit `prewarm` calls always persist regardless of build time.
const AUTO_CACHE_MIN_BUILD_MS: u64 = 1_000;
/// Maximum number of distinct folders retained in the cache directory.
const MAX_CACHED_FOLDERS: usize = 6;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct GitFingerprint {
    head: String,
    index_size: Option<u64>,
    index_mtime_ns: Option<i64>,
    refs_mtime_ns: Option<i64>,
    packed_refs_mtime_ns: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct FolderFingerprint {
    root_mtime_ns: i64,
    root_entries_sha256: String,
    git: Option<GitFingerprint>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct CacheMeta {
    version: u32,
    folder: PathBuf,
    built_at_ms: u64,
    build_ms: u64,
    fingerprint: FolderFingerprint,
    entries: usize,
    kept_count: usize,
    catalog: CatalogMeta,
    hot_newest: Vec<u32>,
    has_base: bool,
    nested_git_heads: Vec<String>,
}

/// Whether the on-disk projection cache is enabled (`CMUX_PROJECT_CACHE=0|false|off` disables it).
pub(super) fn enabled() -> bool {
    enabled_by(std::env::var(CACHE_ENV).ok().as_deref())
}

pub(super) fn enabled_by(value: Option<&str>) -> bool {
    !matches!(value.map(str::trim), Some("0" | "false" | "off"))
}

/// Deferred cache write returned on a slow `serve_head` miss so `extend`, Bring Back base commit,
/// and listing registration never wait on copying cache files to disk. Dropping or committing this
/// handle releases the folder's single-flight `build.lock`.
pub(super) struct PendingPersist {
    _lock: Option<File>,
    folder: PathBuf,
    root_dir: PathBuf,
    fingerprint: FolderFingerprint,
    build_ms: u64,
    base_stage: Option<BaseStage>,
}

impl PendingPersist {
    pub(super) fn commit(self, built: &BuiltProjection, carry_dir: Option<&Path>) {
        if let Err(error) = persist_generation(
            &self.folder,
            &self.root_dir,
            built,
            self.base_stage.as_ref(),
            carry_dir,
            self.fingerprint,
            self.build_ms,
        ) {
            eprintln!("cmux link project: cache save skipped: {error:#}");
        }
    }
}

/// Removes `current.txt` for `folder` so subsequent chats rebuild fresh (used when `--whole-folder`
/// re-projects a frozen folder after local edits).
pub(super) fn invalidate(folder: &Path) {
    let Some(root_dir) = cache_dir_for(folder) else {
        return;
    };
    let _ = std::fs::remove_file(root_dir.join("current.txt"));
}

/// Loads a fresh cached full projection for `folder`, or builds one under a per-folder
/// single-flight lock.
///
/// When `persist_now` is true (explicit `prewarm`), the built generation is persisted before
/// returning. When `persist_now` is false (`serve_head`), fast builds (< [`AUTO_CACHE_MIN_BUILD_MS`])
/// skip cache writes entirely and slow builds return a [`PendingPersist`] handle so callers can
/// persist after `extend`, Bring Back base commit, and listing registration finish.
///
/// Returns `(built, carry, cache_hit, pending_persist)`.
pub(super) fn load_or_build(
    folder: &Path,
    extra_dirs: &[String],
    want_base: bool,
    max_age_override: Option<Duration>,
    persist_now: bool,
) -> anyhow::Result<(BuiltProjection, Option<CarryFiles>, bool, Option<PendingPersist>)> {
    if !enabled() {
        let carry = projection_carry(folder);
        let built = build::build(folder, false, extra_dirs, carry.as_ref(), want_base)?;
        return Ok((built, carry, false, None));
    }

    let Some(root_dir) = cache_dir_for(folder) else {
        let carry = projection_carry(folder);
        let built = build::build(folder, false, extra_dirs, carry.as_ref(), want_base)?;
        return Ok((built, carry, false, None));
    };

    // Lock-free fast path: return immediately when a fresh generation already exists.
    if let Some(hit) = try_load_fresh(folder, &root_dir, extra_dirs, want_base, max_age_override) {
        return Ok((hit, None, true, None));
    }

    // Single-flight build lock per canonical folder: concurrent chats or composer prewarm never
    // run competing multi-million-entry walks on the same disk.
    let lock = acquire_build_lock(&root_dir);

    // Re-check after acquiring the lock: an in-flight builder or prewarm may have just finished.
    if let Some(hit) = try_load_fresh(folder, &root_dir, extra_dirs, want_base, max_age_override) {
        return Ok((hit, None, true, None));
    }

    let fingerprint = capture_fingerprint(folder).ok();
    let build_started = Instant::now();
    let carry = projection_carry(folder);
    // Stage the Bring Back base when caching or when requested so any subsequent chat can commit
    // its base straight from cache.
    let built = build::build(folder, false, extra_dirs, carry.as_ref(), want_base || persist_now)?;
    let build_ms = u64::try_from(build_started.elapsed().as_millis()).unwrap_or(u64::MAX);

    if persist_now {
        if let Some(fingerprint) = fingerprint
            && let Err(error) = persist_generation(
                folder,
                &root_dir,
                &built,
                built.base_stage.as_ref(),
                carry.as_ref().map(|c| c.folder.as_path()),
                fingerprint,
                build_ms,
            )
        {
            eprintln!("cmux link project: cache save skipped: {error:#}");
        }
        return Ok((built, carry, false, None));
    }

    if build_ms < AUTO_CACHE_MIN_BUILD_MS {
        return Ok((built, carry, false, None));
    }

    let pending = fingerprint.map(|fingerprint| PendingPersist {
        _lock: lock,
        folder: folder.to_path_buf(),
        root_dir,
        fingerprint,
        build_ms,
        base_stage: built.base_stage.as_ref().and_then(|stage| stage.try_clone().ok()),
    });
    Ok((built, carry, false, pending))
}

/// Pre-warms `folder`'s full projection cache (no VM socket required).
pub(super) fn prewarm(
    folder: &Path,
    max_age_override: Option<Duration>,
) -> anyhow::Result<serde_json::Value> {
    let started = Instant::now();
    let canonical = std::fs::canonicalize(folder)
        .with_context(|| format!("cannot open {}", folder.display()))?;
    let (built, _carry, cached, _pending) =
        load_or_build(&canonical, &[], true, max_age_override, true)?;
    let ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
    Ok(serde_json::json!({
        "ok": true,
        "cached": cached,
        "entries": built.entries,
        "manifest_bytes": built.snapshot.len(),
        "kept_on_mac": built.kept_count,
        "ms": ms,
    }))
}

fn cache_root() -> Option<PathBuf> {
    cmux_tui_core::platform::workspace_state_dir()
        .map(|dir| dir.join("link-sync").join("projection-cache"))
}

fn cache_dir_for(folder: &Path) -> Option<PathBuf> {
    let hash = format!("{:x}", Sha256::digest(folder.as_os_str().as_bytes()));
    let prefix = hash.get(..24).unwrap_or(&hash);
    cache_root().map(|root| root.join(prefix))
}

fn acquire_build_lock(dir: &Path) -> Option<File> {
    std::fs::create_dir_all(dir).ok()?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("build.lock"))
        .ok()?;
    lock.lock().ok()?;
    Some(lock)
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

fn capture_fingerprint(folder: &Path) -> anyhow::Result<FolderFingerprint> {
    let meta = std::fs::metadata(folder)?;
    let root_mtime_ns = mtime_ns(&meta);
    let mut entries: Vec<(String, u8, u64, i64)> = Vec::new();
    for entry in std::fs::read_dir(folder)?.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let ft = entry.file_type().ok();
        let kind = ft.map_or(0, |ft| {
            if ft.is_dir() {
                1
            } else if ft.is_symlink() {
                2
            } else {
                3
            }
        });
        let (size, entry_mtime_ns) = if kind == 1 {
            (0, 0)
        } else {
            entry.metadata().ok().map_or((0, 0), |m| (m.len(), mtime_ns(&m)))
        };
        entries.push((name_str.to_owned(), kind, size, entry_mtime_ns));
    }
    entries.sort();
    let mut hasher = Sha256::new();
    for (name, kind, size, entry_mtime_ns) in entries {
        hasher.update(name.as_bytes());
        hasher.update([0, kind]);
        hasher.update(size.to_le_bytes());
        hasher.update(entry_mtime_ns.to_le_bytes());
    }
    let root_entries_sha256 = format!("{:x}", hasher.finalize());

    let git = match local::GitDirs::of(folder).ok().flatten() {
        Some(git_dirs) => {
            let head = std::fs::read_to_string(git_dirs.own.join("HEAD"))
                .unwrap_or_default()
                .trim()
                .to_owned();
            let index_meta = std::fs::metadata(git_dirs.own.join("index")).ok();
            let refs_meta = std::fs::metadata(git_dirs.common.join("refs")).ok();
            let packed_meta = std::fs::metadata(git_dirs.common.join("packed-refs")).ok();
            Some(GitFingerprint {
                head,
                index_size: index_meta.as_ref().map(std::fs::Metadata::len),
                index_mtime_ns: index_meta.as_ref().map(mtime_ns),
                refs_mtime_ns: refs_meta.as_ref().map(mtime_ns),
                packed_refs_mtime_ns: packed_meta.as_ref().map(mtime_ns),
            })
        }
        None => None,
    };

    Ok(FolderFingerprint { root_mtime_ns, root_entries_sha256, git })
}

fn try_load_fresh(
    folder: &Path,
    cache_dir: &Path,
    extra_dirs: &[String],
    want_base: bool,
    max_age_override: Option<Duration>,
) -> Option<BuiltProjection> {
    let current_name = std::fs::read_to_string(cache_dir.join("current.txt")).ok()?;
    let gen_name = current_name.trim();
    if gen_name.is_empty() || gen_name.contains('/') || gen_name.contains("..") {
        return None;
    }
    let gen_dir = cache_dir.join(gen_name);
    let meta_bytes = std::fs::read(gen_dir.join("meta.json")).ok()?;
    let meta: CacheMeta = serde_json::from_slice(&meta_bytes).ok()?;
    if meta.version != CACHE_VERSION || meta.folder != folder {
        return None;
    }
    if want_base && !meta.has_base {
        return None;
    }
    let ttl = max_age_override
        .unwrap_or_else(|| if meta.build_ms >= SLOW_BUILD_MS { SLOW_TTL } else { FAST_TTL });
    let age_ms = now_epoch_ms().saturating_sub(meta.built_at_ms);
    if age_ms > u64::try_from(ttl.as_millis()).unwrap_or(u64::MAX) {
        return None;
    }
    let live_fp = capture_fingerprint(folder).ok()?;
    if live_fp != meta.fingerprint {
        return None;
    }

    let snapshot = Snapshot::from_file(File::open(gen_dir.join("snapshot.zst")).ok()?).ok()?;
    let catalog = Catalog::open_cached(folder, &gen_dir, meta.catalog).ok()?;

    // Verify every explicit head directory is present as a directory in the cached catalog so
    // `Offer::Extend` can never fail `projection.extend_not_superset`.
    for dir in extra_dirs {
        if dir.is_empty() {
            continue;
        }
        let idx = catalog.resolve(dir)?;
        let entry = catalog.entry(idx).ok()??;
        if entry.kind != cmux_projection::manifest::Kind::Dir {
            return None;
        }
    }

    let base_stage = if want_base {
        Some(BaseStage::open_cached(&gen_dir, meta.nested_git_heads).ok()?)
    } else {
        None
    };

    Some(BuiltProjection {
        catalog,
        snapshot,
        hot_newest: meta.hot_newest,
        base_stage,
        dirs: extra_dirs.to_vec(),
        entries: meta.entries,
        kept_count: meta.kept_count,
    })
}

fn persist_generation(
    folder: &Path,
    cache_dir: &Path,
    built: &BuiltProjection,
    base_stage: Option<&BaseStage>,
    carry_dir: Option<&Path>,
    fingerprint: FolderFingerprint,
    build_ms: u64,
) -> anyhow::Result<()> {
    std::fs::create_dir_all(cache_dir)?;
    let built_at_ms = now_epoch_ms();
    let gen_name = format!("gen-{built_at_ms}-{}", std::process::id());
    let gen_dir = cache_dir.join(&gen_name);
    std::fs::create_dir_all(&gen_dir)?;

    let write_res = (|| -> anyhow::Result<()> {
        built.snapshot.copy_to(&gen_dir.join("snapshot.zst"))?;
        let catalog_meta = built.catalog.persist_to(&gen_dir, carry_dir)?;
        let (has_base, nested_git_heads) = match base_stage {
            Some(stage) => (true, stage.persist_to(&gen_dir)?),
            None => (false, Vec::new()),
        };
        let meta = CacheMeta {
            version: CACHE_VERSION,
            folder: folder.to_path_buf(),
            built_at_ms,
            build_ms,
            fingerprint,
            entries: built.entries,
            kept_count: built.kept_count,
            catalog: catalog_meta,
            hot_newest: built.hot_newest.clone(),
            has_base,
            nested_git_heads,
        };
        let meta_bytes = serde_json::to_vec(&meta)?;
        std::fs::write(gen_dir.join("meta.json"), meta_bytes)?;

        let tmp_current = cache_dir.join(format!(".current.{}.tmp", std::process::id()));
        {
            let mut file = File::create(&tmp_current)?;
            file.write_all(gen_name.as_bytes())?;
            file.write_all(b"\n")?;
            file.flush()?;
        }
        std::fs::rename(&tmp_current, cache_dir.join("current.txt"))?;
        Ok(())
    })();

    if let Err(error) = write_res {
        let _ = std::fs::remove_dir_all(&gen_dir);
        return Err(error);
    }

    // Remove older generations in this folder's cache directory (open fds remain valid on Unix).
    if let Ok(entries) = std::fs::read_dir(cache_dir) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            if let Some(name_str) = name.to_str()
                && name_str.starts_with("gen-")
                && name_str != gen_name
            {
                let _ = std::fs::remove_dir_all(entry.path());
            }
        }
    }

    prune_old_folders(cache_dir);
    Ok(())
}

fn prune_old_folders(keep: &Path) {
    let Some(root) = cache_root() else {
        return;
    };
    let Ok(entries) = std::fs::read_dir(&root) else {
        return;
    };
    let mut dirs: Vec<(SystemTime, PathBuf)> = entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            if !path.is_dir() {
                return None;
            }
            let modified = std::fs::metadata(path.join("current.txt"))
                .or_else(|_| entry.metadata())
                .and_then(|m| m.modified())
                .unwrap_or(UNIX_EPOCH);
            Some((modified, path))
        })
        .collect();
    if dirs.len() <= MAX_CACHED_FOLDERS {
        return;
    }
    dirs.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, path) in dirs.into_iter().skip(MAX_CACHED_FOLDERS) {
        if path != keep {
            let _ = std::fs::remove_dir_all(path);
        }
    }
}
