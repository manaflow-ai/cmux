//! How full a disk is, and how many bytes a folder holds on it.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use serde::Serialize;

#[cfg(target_os = "macos")]
#[path = "disk_macos.rs"]
mod macos_bulk;

/// A filesystem's size and free space, in bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Usage {
    pub total: u64,
    /// What an unprivileged user may still write.
    pub available: u64,
}

impl Usage {
    /// The used share, from 0 to 1: what is not available to the user.
    pub fn used_fraction(&self) -> f64 {
        if self.total == 0 {
            return 0.0;
        }
        1.0 - (self.available as f64 / self.total as f64)
    }
}

/// The filesystem `path` is on.
#[cfg(unix)]
pub fn usage(path: &Path) -> Option<Usage> {
    use std::os::unix::ffi::OsStrExt;
    let raw = path.as_os_str().as_bytes();
    let mut stack = [0u8; 512];
    let mut heap = Vec::new();
    let ptr = if raw.len() < stack.len()
        && let Some(dst) = stack.get_mut(..raw.len())
    {
        dst.copy_from_slice(raw);
        if let Some(nul) = stack.get_mut(raw.len()) {
            *nul = 0;
        }
        stack.as_ptr()
    } else {
        heap.reserve_exact(raw.len() + 1);
        heap.extend_from_slice(raw);
        heap.push(0);
        heap.as_ptr()
    };
    let mut stat = std::mem::MaybeUninit::<libc::statvfs>::zeroed();
    // SAFETY: `ptr` points to a NUL-terminated buffer (`stack` or `heap`) that outlives
    // the call; `stat` is written by statvfs(3) before it is read.
    let status = unsafe { libc::statvfs(ptr.cast(), stat.as_mut_ptr()) };
    if status != 0 {
        return None;
    }
    // SAFETY: statvfs returned 0, so it filled `stat`.
    let stat = unsafe { stat.assume_init() };
    // The field types differ by platform (u32 on macOS, u64 on Linux).
    #[allow(clippy::unnecessary_cast)]
    let (block, blocks, available) =
        ((stat.f_frsize as u64).max(1), stat.f_blocks as u64, stat.f_bavail as u64);
    Some(Usage { total: blocks.saturating_mul(block), available: available.saturating_mul(block) })
}

#[cfg(not(unix))]
pub fn usage(_path: &Path) -> Option<Usage> {
    None
}

/// The bytes a folder takes on disk, and those of the listed subfolders in
/// it (each counted in the total too).
#[derive(Debug, Default, Clone)]
pub struct Sizes {
    pub total: u64,
    pub parts: HashMap<PathBuf, u64>,
    /// The walk stopped at its deadline: the numbers are lower bounds.
    pub partial: bool,
}

const MAX_WALK_WORKERS: usize = 8;

/// One directory's immediate scan result (total bytes, per-part bytes, subdirs,
/// and counters for `walk_memo`).
struct DirResult {
    total: u64,
    stats: u64,
    dirs: u64,
    subdirs: Vec<(PathBuf, Option<usize>, usize)>,
}

struct WalkCtx<'a> {
    wanted: &'a HashMap<PathBuf, usize>,
    wanted_names: std::collections::HashSet<&'a std::ffi::OsStr>,
    max_wanted_depth: usize,
    device: Option<u64>,
    deadline: Instant,
    timed_out: &'a AtomicBool,
}

#[cfg(any(not(target_os = "linux"), test))]
fn scan_dir_portable(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
) -> DirResult {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return DirResult { total: 0, stats: 0, dirs: 0, subdirs: Vec::new() };
    };
    let mut total = 0u64;
    let mut stats = 0u64;
    let mut subdirs = Vec::new();
    let check_wanted = owner.is_none() && !ctx.wanted.is_empty() && depth < ctx.max_wanted_depth;

    for entry in entries.flatten() {
        if (stats & 1023) == 0
            && (ctx.timed_out.load(Ordering::Relaxed) || Instant::now() >= ctx.deadline)
        {
            ctx.timed_out.store(true, Ordering::Relaxed);
            break;
        }
        let path = entry.path();
        stats = stats.saturating_add(1);
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        let bytes = allocated(&meta);
        let entry_owner = match owner {
            Some(idx) => Some(idx),
            None if check_wanted => ctx.wanted.get(&path).copied(),
            None => None,
        };
        total = total.saturating_add(bytes);
        if let Some(part_total) = entry_owner.and_then(|idx| part_totals.get_mut(idx)) {
            *part_total = part_total.saturating_add(bytes);
        }
        if meta.is_dir() && ctx.device.is_none_or(|d| device_of(&meta) == d) {
            subdirs.push((path, entry_owner, depth.saturating_add(1)));
        }
    }
    DirResult { total, stats, dirs: 1, subdirs }
}

#[cfg(target_os = "macos")]
fn scan_dir(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
    buf: &mut [u8],
) -> DirResult {
    if let Some(res) = macos_bulk::scan_dir_sizes(dir, owner, depth, ctx, part_totals, buf) {
        return res;
    }
    scan_dir_portable(dir, owner, depth, ctx, part_totals)
}

#[cfg(target_os = "linux")]
pub(crate) struct RawDir(pub(crate) *mut libc::DIR);

#[cfg(target_os = "linux")]
impl Drop for RawDir {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was returned by `fdopendir` and has not been closed yet.
            unsafe {
                libc::closedir(self.0);
            }
        }
    }
}

#[cfg(target_os = "linux")]
pub(crate) fn open_dir_linux(dir: &Path) -> Option<RawDir> {
    use std::os::unix::ffi::OsStrExt;
    let raw = dir.as_os_str().as_bytes();
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = if raw.len() < 4096 {
        let mut stack = [0u8; 4096];
        if let Some(dst) = stack.get_mut(..raw.len()) {
            dst.copy_from_slice(raw);
        }
        // SAFETY: `stack` is NUL-terminated (zero-initialized past `raw.len()`) and outlives `open(2)`.
        unsafe { libc::open(stack.as_ptr().cast(), flags) }
    } else {
        let mut cpath = Vec::with_capacity(raw.len().saturating_add(1));
        cpath.extend_from_slice(raw);
        cpath.push(0);
        // SAFETY: `cpath` is NUL-terminated and outlives `open(2)`.
        unsafe { libc::open(cpath.as_ptr().cast(), flags) }
    };
    if fd < 0 {
        return None;
    }
    // SAFETY: `fd` is a valid open directory fd; ownership transfers to `fdopendir`.
    let dirp = unsafe { libc::fdopendir(fd) };
    if dirp.is_null() {
        // SAFETY: `fdopendir` failed, so we still own `fd`.
        unsafe {
            libc::close(fd);
        }
        return None;
    }
    Some(RawDir(dirp))
}

#[cfg(target_os = "linux")]
#[inline]
pub(crate) fn stat_mtime_ms(st: &libc::stat) -> Option<u64> {
    let ms = (st.st_mtime as i128)
        .checked_mul(1000)?
        .checked_add((st.st_mtime_nsec as i128) / 1_000_000)?;
    u64::try_from(ms).ok()
}

#[cfg(target_os = "linux")]
fn scan_dir_linux(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
) -> DirResult {
    use std::ffi::{CStr, OsStr};
    use std::os::unix::ffi::OsStrExt;

    let Some(raw_dir) = open_dir_linux(dir) else {
        return DirResult { total: 0, stats: 0, dirs: 0, subdirs: Vec::new() };
    };
    // SAFETY: `raw_dir.0` is a valid open `DIR*`.
    let dirfd = unsafe { libc::dirfd(raw_dir.0) };
    if dirfd < 0 {
        return DirResult { total: 0, stats: 0, dirs: 0, subdirs: Vec::new() };
    }

    let mut total = 0u64;
    let mut stats = 0u64;
    let mut subdirs = Vec::new();
    let check_wanted = owner.is_none() && !ctx.wanted.is_empty() && depth < ctx.max_wanted_depth;

    loop {
        if (stats & 1023) == 0
            && (ctx.timed_out.load(Ordering::Relaxed) || Instant::now() >= ctx.deadline)
        {
            ctx.timed_out.store(true, Ordering::Relaxed);
            break;
        }
        // SAFETY: `raw_dir.0` is a valid open `DIR*` exclusively owned by this thread.
        let ent = unsafe { libc::readdir(raw_dir.0) };
        if ent.is_null() {
            break;
        }
        // SAFETY: `ent` is non-null and `d_name` is a NUL-terminated C string.
        let name_ptr = unsafe { (*ent).d_name.as_ptr() };
        let name_bytes = unsafe { CStr::from_ptr(name_ptr).to_bytes() };
        if name_bytes == b"." || name_bytes == b".." {
            continue;
        }
        stats = stats.saturating_add(1);
        let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: `dirfd` is open, `name_ptr` is NUL-terminated, and `st` is written on 0 return.
        if unsafe { libc::fstatat(dirfd, name_ptr, st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) }
            != 0
        {
            continue;
        }
        // SAFETY: `fstatat` returned 0, so `st` is initialized.
        let st = unsafe { st.assume_init() };
        let bytes = u64::try_from(st.st_blocks).unwrap_or(0).saturating_mul(512);
        let is_dir = (st.st_mode & libc::S_IFMT) == libc::S_IFDIR;
        let enter_dir = is_dir && ctx.device.is_none_or(|d| st.st_dev == d);
        let name_os = OsStr::from_bytes(name_bytes);
        let mut joined: Option<PathBuf> = None;
        let entry_owner = match owner {
            Some(idx) => Some(idx),
            None if check_wanted && ctx.wanted_names.contains(name_os) => {
                let p = dir.join(name_os);
                let found = ctx.wanted.get(&p).copied();
                joined = Some(p);
                found
            }
            None => None,
        };
        total = total.saturating_add(bytes);
        if let Some(part_total) = entry_owner.and_then(|idx| part_totals.get_mut(idx)) {
            *part_total = part_total.saturating_add(bytes);
        }
        if enter_dir {
            let path = joined.unwrap_or_else(|| dir.join(name_os));
            subdirs.push((path, entry_owner, depth.saturating_add(1)));
        }
    }
    DirResult { total, stats, dirs: 1, subdirs }
}

#[cfg(target_os = "linux")]
fn scan_dir(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
    _buf: &mut [u8],
) -> DirResult {
    scan_dir_linux(dir, owner, depth, ctx, part_totals)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn scan_dir(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
    _buf: &mut [u8],
) -> DirResult {
    scan_dir_portable(dir, owner, depth, ctx, part_totals)
}

/// Walks `root` once, without following links or entering other
/// filesystems, adding up the blocks each file takes. A folder in `parts`
/// (relative to `root`) is summed on its own as well. Unreadable entries
/// count as nothing.
pub fn sizes(root: &Path, parts: &[PathBuf], deadline: Instant) -> Sizes {
    let mut sizes = Sizes::default();
    if Instant::now() >= deadline {
        sizes.partial = true;
        return sizes;
    }

    let wanted: HashMap<PathBuf, usize> =
        parts.iter().enumerate().map(|(i, part)| (root.join(part), i)).collect();
    let wanted_names: std::collections::HashSet<&std::ffi::OsStr> =
        parts.iter().filter_map(|p| p.file_name()).collect();
    let max_wanted_depth = parts.iter().map(|p| p.components().count()).max().unwrap_or(0);
    let device = device(root);
    let timed_out = AtomicBool::new(false);
    let ctx = WalkCtx {
        wanted: &wanted,
        wanted_names,
        max_wanted_depth,
        device,
        deadline,
        timed_out: &timed_out,
    };

    let mut part_totals = vec![0u64; parts.len()];
    #[cfg(target_os = "macos")]
    let mut root_buf = vec![0u8; macos_bulk::BULK_BUF_SIZE];
    #[cfg(not(target_os = "macos"))]
    let mut root_buf = Vec::new();

    let first = scan_dir(root, None, 0, &ctx, &mut part_totals, &mut root_buf);
    sizes.total = sizes.total.saturating_add(first.total);
    let mut total_dirs = first.dirs;
    let mut total_stats = first.stats;

    let workers = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, MAX_WALK_WORKERS)
        .min(first.subdirs.len());

    if workers <= 1 {
        let mut stack = first.subdirs;
        while let Some((dir, owner, depth)) = stack.pop() {
            if timed_out.load(Ordering::Relaxed) || Instant::now() >= deadline {
                timed_out.store(true, Ordering::Relaxed);
                break;
            }
            let res = scan_dir(&dir, owner, depth, &ctx, &mut part_totals, &mut root_buf);
            sizes.total = sizes.total.saturating_add(res.total);
            total_dirs = total_dirs.saturating_add(res.dirs);
            total_stats = total_stats.saturating_add(res.stats);
            stack.extend(res.subdirs);
        }
    } else {
        struct SharedQueue {
            queue: VecDeque<(PathBuf, Option<usize>, usize)>,
            active: usize,
            done: bool,
        }
        let shared = (
            Mutex::new(SharedQueue {
                queue: VecDeque::from(first.subdirs),
                active: 0,
                done: false,
            }),
            std::sync::Condvar::new(),
        );
        let donate_threshold = workers.saturating_mul(2);
        let parts_len = parts.len();
        let ctx_ref = &ctx;
        let shared_ref = &shared;

        let worker_results: Vec<(u64, u64, u64, Vec<u64>)> = std::thread::scope(|s| {
            let mut handles = Vec::with_capacity(workers);
            for _ in 0..workers {
                handles.push(s.spawn(move || {
                    let mut w_total = 0u64;
                    let mut w_dirs = 0u64;
                    let mut w_stats = 0u64;
                    let mut w_parts = vec![0u64; parts_len];
                    #[cfg(target_os = "macos")]
                    let mut w_buf = vec![0u8; macos_bulk::BULK_BUF_SIZE];
                    #[cfg(not(target_os = "macos"))]
                    let mut w_buf = Vec::new();
                    let mut local_stack: Vec<(PathBuf, Option<usize>, usize)> = Vec::new();

                    loop {
                        if local_stack.is_empty() {
                            let (lock, cvar) = shared_ref;
                            let mut guard = lock.lock().unwrap_or_else(|e| e.into_inner());
                            loop {
                                if ctx_ref.timed_out.load(Ordering::Relaxed) {
                                    guard.done = true;
                                    cvar.notify_all();
                                    return (w_total, w_dirs, w_stats, w_parts);
                                }
                                if let Some(item) = guard.queue.pop_back() {
                                    guard.active = guard.active.saturating_add(1);
                                    local_stack.push(item);
                                    break;
                                }
                                if guard.active == 0 {
                                    guard.done = true;
                                    cvar.notify_all();
                                    return (w_total, w_dirs, w_stats, w_parts);
                                }
                                guard = cvar.wait(guard).unwrap_or_else(|e| e.into_inner());
                            }
                        }

                        while let Some((dir, owner, depth)) = local_stack.pop() {
                            if ctx_ref.timed_out.load(Ordering::Relaxed)
                                || Instant::now() >= ctx_ref.deadline
                            {
                                ctx_ref.timed_out.store(true, Ordering::Relaxed);
                                local_stack.clear();
                                break;
                            }
                            let mut res =
                                scan_dir(&dir, owner, depth, ctx_ref, &mut w_parts, &mut w_buf);
                            w_total = w_total.saturating_add(res.total);
                            w_dirs = w_dirs.saturating_add(res.dirs);
                            w_stats = w_stats.saturating_add(res.stats);
                            if res.subdirs.len() > 1 {
                                let (lock, cvar) = shared_ref;
                                if let Ok(mut guard) = lock.try_lock()
                                    && guard.queue.len() < donate_threshold
                                    && let Some(keep) = res.subdirs.pop()
                                {
                                    guard.queue.extend(res.subdirs.drain(..));
                                    cvar.notify_all();
                                    local_stack.push(keep);
                                    continue;
                                }
                            }
                            local_stack.extend(res.subdirs);
                        }

                        let (lock, cvar) = shared_ref;
                        let mut guard = lock.lock().unwrap_or_else(|e| e.into_inner());
                        guard.active = guard.active.saturating_sub(1);
                        if (guard.queue.is_empty() && guard.active == 0)
                            || ctx_ref.timed_out.load(Ordering::Relaxed)
                        {
                            guard.done = true;
                            cvar.notify_all();
                        }
                    }
                }));
            }
            handles.into_iter().map(|h| h.join().unwrap_or((0, 0, 0, Vec::new()))).collect()
        });

        for (wt, wd, ws, wp) in worker_results {
            sizes.total = sizes.total.saturating_add(wt);
            total_dirs = total_dirs.saturating_add(wd);
            total_stats = total_stats.saturating_add(ws);
            for (dst, src) in part_totals.iter_mut().zip(wp) {
                *dst = dst.saturating_add(src);
            }
        }
    }

    crate::walk_memo::count(|c| {
        c.dirs = c.dirs.saturating_add(total_dirs);
        c.stats = c.stats.saturating_add(total_stats);
    });

    for (part, bytes) in parts.iter().zip(part_totals) {
        if bytes > 0 {
            let entry = sizes.parts.entry(part.clone()).or_default();
            *entry = entry.saturating_add(bytes);
        }
    }
    sizes.partial = timed_out.load(Ordering::Relaxed);
    sizes
}

/// Walks `folder` down to `max_depth` (at most `limit` entries) to compute its
/// newest modification timestamp in milliseconds since the Unix epoch.
///
/// Returns `(None, seen)` when `folder` or any visited directory is unreadable,
/// when more than `limit` entries are seen, or (when `reject_special` is true)
/// when a socket, FIFO, or device node is encountered.
pub(crate) fn activity_walk(
    folder: &Path,
    max_depth: usize,
    limit: usize,
    reject_special: bool,
) -> (Option<u64>, u64) {
    #[cfg(target_os = "macos")]
    {
        macos_bulk::activity_walk(folder, max_depth, limit, reject_special)
    }
    #[cfg(target_os = "linux")]
    {
        use std::ffi::{CStr, OsStr};
        use std::os::unix::ffi::OsStrExt;

        let mut seen = 0u64;
        let newest = (|| {
            let mut newest = modified_ms(&std::fs::symlink_metadata(folder).ok()?)?;
            let mut stack = vec![(folder.to_path_buf(), 0usize)];
            while let Some((dir, depth)) = stack.pop() {
                let raw_dir = open_dir_linux(&dir)?;
                // SAFETY: `raw_dir.0` is a valid open `DIR*`.
                let dirfd = unsafe { libc::dirfd(raw_dir.0) };
                if dirfd < 0 {
                    return None;
                }
                loop {
                    // SAFETY: `__errno_location` returns a valid thread-local errno pointer.
                    unsafe {
                        *libc::__errno_location() = 0;
                    }
                    // SAFETY: `raw_dir.0` is exclusively owned by this thread.
                    let ent = unsafe { libc::readdir(raw_dir.0) };
                    if ent.is_null() {
                        // SAFETY: `__errno_location` returns a valid thread-local errno pointer.
                        if unsafe { *libc::__errno_location() } != 0 {
                            return None;
                        }
                        break;
                    }
                    // SAFETY: `ent` is non-null and `d_name` is a NUL-terminated C string.
                    let name_ptr = unsafe { (*ent).d_name.as_ptr() };
                    let name_bytes = unsafe { CStr::from_ptr(name_ptr).to_bytes() };
                    if name_bytes == b"." || name_bytes == b".." {
                        continue;
                    }
                    seen = seen.saturating_add(1);
                    if seen > limit as u64 {
                        return None;
                    }
                    // SAFETY: `ent` is non-null.
                    let d_type = unsafe { (*ent).d_type };
                    if reject_special
                        && matches!(
                            d_type,
                            libc::DT_SOCK | libc::DT_FIFO | libc::DT_BLK | libc::DT_CHR
                        )
                    {
                        return None;
                    }
                    let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                    // SAFETY: `dirfd` is open, `name_ptr` is NUL-terminated, `st` written on 0.
                    if unsafe {
                        libc::fstatat(dirfd, name_ptr, st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW)
                    } != 0
                    {
                        return None;
                    }
                    // SAFETY: `fstatat` returned 0, so `st` is initialized.
                    let st = unsafe { st.assume_init() };
                    let ftype = st.st_mode & libc::S_IFMT;
                    if reject_special
                        && matches!(
                            ftype,
                            libc::S_IFSOCK | libc::S_IFIFO | libc::S_IFBLK | libc::S_IFCHR
                        )
                    {
                        return None;
                    }
                    if let Some(ms) = stat_mtime_ms(&st) {
                        newest = newest.max(ms);
                    }
                    if ftype == libc::S_IFDIR && depth.saturating_add(1) < max_depth {
                        stack.push((
                            dir.join(OsStr::from_bytes(name_bytes)),
                            depth.saturating_add(1),
                        ));
                    }
                }
            }
            Some(newest)
        })();
        (newest, seen)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let mut seen = 0u64;
        let newest = (|| {
            let mut newest = modified_ms(&std::fs::symlink_metadata(folder).ok()?)?;
            let mut stack = vec![(folder.to_path_buf(), 0usize)];
            while let Some((dir, depth)) = stack.pop() {
                for entry in std::fs::read_dir(&dir).ok()? {
                    let path = entry.ok()?.path();
                    seen = seen.saturating_add(1);
                    if seen > limit as u64 {
                        return None;
                    }
                    let meta = std::fs::symlink_metadata(&path).ok()?;
                    if reject_special && is_special(&meta) {
                        return None;
                    }
                    if let Some(ms) = modified_ms(&meta) {
                        newest = newest.max(ms);
                    }
                    if meta.is_dir() && depth.saturating_add(1) < max_depth {
                        stack.push((path, depth.saturating_add(1)));
                    }
                }
            }
            Some(newest)
        })();
        (newest, seen)
    }
}

pub(crate) fn modified_ms(meta: &std::fs::Metadata) -> Option<u64> {
    meta.modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok())
}

#[cfg(all(unix, not(target_os = "linux")))]
fn is_special(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::FileTypeExt;
    let t = meta.file_type();
    t.is_socket() || t.is_fifo() || t.is_block_device() || t.is_char_device()
}

#[cfg(not(unix))]
fn is_special(_meta: &std::fs::Metadata) -> bool {
    false
}

/// `sizes`, answered from the pass's walk memo when it stands
/// (`walk_memo`): a pass measures again only what outlived its time to
/// live, within its walk budget.
pub fn sizes_memo(root: &Path, parts: &[PathBuf], deadline: Instant) -> Sizes {
    crate::walk_memo::sizes(root, parts, crate::inventory::now_ms(), || {
        sizes(root, parts, deadline)
    })
}

#[cfg(all(unix, any(not(target_os = "linux"), test)))]
fn allocated(meta: &std::fs::Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    meta.blocks().saturating_mul(512)
}

#[cfg(not(unix))]
fn allocated(meta: &std::fs::Metadata) -> u64 {
    meta.len()
}

#[cfg(unix)]
fn device_of(meta: &std::fs::Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    meta.dev()
}

#[cfg(not(unix))]
fn device_of(_meta: &std::fs::Metadata) -> u64 {
    0
}

fn device(path: &Path) -> Option<u64> {
    std::fs::symlink_metadata(path).ok().map(|meta| device_of(&meta))
}

#[cfg(test)]
#[path = "disk_care_tests.rs"]
mod care_tests;
