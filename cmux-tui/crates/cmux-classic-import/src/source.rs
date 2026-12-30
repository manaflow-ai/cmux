//! Which classic save a run reads, what identifies a save, and whether
//! classic is running and may still save.
//!
//! Classic saves `~/Library/Application Support/cmux/session-<bundle>.json`
//! per channel, a `-previous` copy, and archives in `session-history/`. The
//! finder reads the channel saved last, whichever classic app that was;
//! equal save times go to this build's own channel. When no file of that
//! channel decodes, the next channel's are read. Classic debug builds are
//! never a source.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// Classic's shipping channels, stable first.
pub const CHANNELS: [&str; 4] = [
    "com.cmuxterm.app",
    "com.cmuxterm.app.nightly",
    "com.cmuxterm.app.rc",
    "com.cmuxterm.app.staging",
];

/// The classic session file a run read, and what tells a later save of it
/// apart. Its JSON is the ledger's `source`, as earlier builds wrote it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Source {
    /// The file read (the session file, its `-previous` copy, or an archive).
    pub path: String,
    /// The classic bundle id whose session it is.
    #[serde(rename = "bundleID")]
    pub bundle_id: String,
    pub size: u64,
    /// Its modification time, seconds since 1970.
    #[serde(rename = "modifiedAt")]
    pub modified_at: f64,
    /// The snapshot's own `createdAt`.
    #[serde(rename = "createdAt", default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<f64>,
}

impl Source {
    /// Whether `other` is the same save of the same channel's session. The
    /// path is left out: the session file and its `-previous` copy of one
    /// save are the same state.
    pub fn is_same_save(&self, other: &Source) -> bool {
        self.bundle_id == other.bundle_id
            && match self.created_at {
                Some(created) => other.created_at == Some(created),
                None => self.size == other.size && self.modified_at == other.modified_at,
            }
    }
}

/// Seconds since 1970.
pub fn seconds(time: SystemTime) -> f64 {
    match time.duration_since(UNIX_EPOCH) {
        Ok(after) => after.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    }
}

/// Whether `path` is a regular file itself, not a link to one.
pub(crate) fn is_regular(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_file())
}

/// Checks whether `path` is a regular file (not a symlink) and returns its
/// modification time, using a single `symlink_metadata` syscall for regular
/// files and falling back to `metadata` only when `path` is a symlink.
fn probe_regular_and_modified(path: &Path) -> (bool, Option<SystemTime>) {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return (false, None);
    };
    let ft = meta.file_type();
    if ft.is_file() {
        return (true, meta.modified().ok());
    }
    if ft.is_symlink() {
        return (false, std::fs::metadata(path).ok().and_then(|m| m.modified().ok()));
    }
    (false, meta.modified().ok())
}

/// Parses `<prefix><digits>...json` returning the leading decimal timestamp without allocating.
fn archive_millis(name: &str, prefix: &str) -> Option<u64> {
    if !name.ends_with(".json") {
        return None;
    }
    let rest = name.strip_prefix(prefix)?;
    let digit_end = rest.bytes().take_while(u8::is_ascii_digit).count();
    if digit_end == 0 {
        return None;
    }
    Some(rest.get(..digit_end).and_then(|d| d.parse().ok()).unwrap_or(0))
}

/// Classifies `session-<channel>-<millis>...json` into one of `CHANNELS` in a single pass.
fn classify_channel_archive(name: &str) -> Option<(usize, u64)> {
    if !name.ends_with(".json") {
        return None;
    }
    let after_session = name.strip_prefix("session-")?;
    for (index, &channel) in CHANNELS.iter().enumerate() {
        let Some(after_ch) = after_session.strip_prefix(channel) else { continue };
        let Some(rest) = after_ch.strip_prefix('-') else { continue };
        let digit_end = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digit_end == 0 {
            continue;
        }
        return Some((index, rest.get(..digit_end).and_then(|d| d.parse().ok()).unwrap_or(0)));
    }
    None
}

fn modified(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).ok()?.modified().ok()
}

/// Finds the classic session file a run reads, without reading it.
#[derive(Debug, Clone)]
pub struct Finder {
    /// The Application Support folder (classic's files are in its `cmux` folder).
    pub support: PathBuf,
    /// This build's bundle id; none prefers no channel.
    pub own_bundle_id: Option<String>,
}

impl Finder {
    pub fn new(support: &Path, own_bundle_id: Option<&str>) -> Self {
        Self { support: support.to_path_buf(), own_bundle_id: own_bundle_id.map(str::to_string) }
    }

    /// The classic channel this build replaces: its bundle id without a
    /// cmux NEXT suffix (`com.cmuxterm.app.nightly.cmux-next` is nightly).
    pub fn own_channel(&self) -> Option<&'static str> {
        let own = self.own_bundle_id.as_deref()?;
        CHANNELS.iter().rev().copied().find(|channel| {
            own == *channel || own.strip_prefix(channel).is_some_and(|rest| rest.starts_with('.'))
        })
    }

    /// The channel to read: the one whose session changed last.
    pub fn channel(&self) -> Option<&'static str> {
        self.channels_by_recency().into_iter().next()
    }

    /// Every channel classic saved, the newest save first; equal times put
    /// this build's own channel first, then stable before nightly, rc and
    /// staging. A channel whose session file is gone still counts by its
    /// `-previous` copy, then its newest archive. A cmux NEXT nightly
    /// installed beside the classic stable someone still uses brings
    /// stable's session, not an older classic nightly one.
    pub fn channels_by_recency(&self) -> Vec<&'static str> {
        let own = self.own_channel();
        let mut archives: Option<[Option<PathBuf>; CHANNELS.len()]> = None;
        let mut saved: Vec<(&'static str, SystemTime, isize)> = Vec::with_capacity(CHANNELS.len());
        for (index, &channel) in CHANNELS.iter().enumerate() {
            let date = modified(&self.primary(channel))
                .or_else(|| modified(&self.previous(channel)))
                .or_else(|| {
                    let scanned = archives.get_or_insert_with(|| self.scan_all_archives());
                    let archive = scanned.get(index).and_then(Option::as_ref)?;
                    modified(archive)
                });
            let Some(date) = date else { continue };
            let rank = if Some(channel) == own { -1 } else { index as isize };
            saved.push((channel, date, rank));
        }
        saved.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
        saved.into_iter().map(|(channel, _, _)| channel).collect()
    }

    /// [`Finder::candidates`] of every channel in
    /// [`Finder::channels_by_recency`] order: a reader that cannot decode
    /// the newest channel's files goes on to the next.
    pub fn all_candidates(&self) -> Vec<(PathBuf, String)> {
        struct SavedChannel {
            index: usize,
            channel: &'static str,
            date: SystemTime,
            rank: isize,
            primary: PathBuf,
            primary_reg: bool,
            previous: PathBuf,
            previous_reg: bool,
        }
        let own = self.own_channel();
        let archives = self.scan_all_archives();
        let mut saved: Vec<SavedChannel> = Vec::with_capacity(CHANNELS.len());
        for (index, &channel) in CHANNELS.iter().enumerate() {
            let primary = self.primary(channel);
            let (primary_reg, primary_mod) = probe_regular_and_modified(&primary);
            let previous = self.previous(channel);
            let (previous_reg, previous_mod) = probe_regular_and_modified(&previous);
            let date = primary_mod.or(previous_mod).or_else(|| {
                let archive = archives.get(index).and_then(Option::as_ref)?;
                modified(archive)
            });
            let Some(date) = date else { continue };
            let rank = if Some(channel) == own { -1 } else { index as isize };
            saved.push(SavedChannel {
                index,
                channel,
                date,
                rank,
                primary,
                primary_reg,
                previous,
                previous_reg,
            });
        }
        saved.sort_by(|a, b| b.date.cmp(&a.date).then(a.rank.cmp(&b.rank)));
        let mut out = Vec::with_capacity(saved.len().saturating_mul(3));
        for item in saved {
            if item.primary_reg {
                out.push((item.primary, item.channel.to_string()));
            }
            if item.previous_reg {
                out.push((item.previous, item.channel.to_string()));
            }
            if let Some(archive) = archives.get(item.index).and_then(Option::as_ref)
                && is_regular(archive)
            {
                out.push((archive.clone(), item.channel.to_string()));
            }
        }
        out
    }

    /// Metadata of a bounded set of paths. The archive directory's mtime changes
    /// when Classic adds an archive, so the offer need never open the directory.
    pub fn session_metadata(&self) -> Vec<(usize, u64, u128)> {
        let paths =
            CHANNELS.iter().flat_map(|channel| [self.primary(channel), self.previous(channel)]);
        paths
            .chain(std::iter::once(self.folder().join("session-history")))
            .enumerate()
            .filter_map(|(index, path)| {
                let stat = std::fs::symlink_metadata(path).ok()?;
                if index == CHANNELS.len().saturating_mul(2) {
                    if !stat.is_dir() {
                        return None;
                    }
                } else if !stat.is_file() {
                    return None;
                }
                let nanos =
                    stat.modified().ok()?.duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos();
                Some((index, stat.len(), nanos))
            })
            .collect()
    }

    /// The files to try, best first, for `channel` (else [`Finder::channel`]):
    /// the session file, its `-previous` copy, then the newest archive.
    pub fn candidates(&self, channel: Option<&str>) -> Vec<(PathBuf, String)> {
        let Some(channel) =
            channel.map(str::to_string).or_else(|| self.channel().map(str::to_string))
        else {
            return Vec::new();
        };
        let mut files = vec![self.primary(&channel), self.previous(&channel)];
        files.extend(self.newest_archive(&channel));
        files
            .into_iter()
            .filter(|file| is_regular(file))
            .map(|file| (file, channel.clone()))
            .collect()
    }

    /// `channel`'s newest `session-history` archive, found in a single pass with no sort.
    fn newest_archive(&self, channel: &str) -> Option<PathBuf> {
        let history = self.folder().join("session-history");
        let prefix = format!("session-{channel}-");
        let Ok(entries) = std::fs::read_dir(&history) else {
            return None;
        };
        let mut best: Option<(u64, String)> = None;
        for entry in entries.flatten() {
            let Ok(name) = entry.file_name().into_string() else { continue };
            let Some(millis) = archive_millis(&name, &prefix) else { continue };
            let replace = match &best {
                None => true,
                Some((best_millis, best_name)) => {
                    millis > *best_millis || (millis == *best_millis && name < *best_name)
                }
            };
            if replace {
                best = Some((millis, name));
            }
        }
        best.map(|(_, newest)| history.join(newest))
    }

    /// Scans `session-history/` once and returns the newest archive for each shipping channel.
    fn scan_all_archives(&self) -> [Option<PathBuf>; CHANNELS.len()] {
        let history = self.folder().join("session-history");
        let Ok(entries) = std::fs::read_dir(&history) else {
            return [None, None, None, None];
        };
        let mut best: [Option<(u64, String)>; CHANNELS.len()] = [None, None, None, None];
        for entry in entries.flatten() {
            let Ok(name) = entry.file_name().into_string() else { continue };
            let Some((channel_idx, millis)) = classify_channel_archive(&name) else { continue };
            let Some(slot) = best.get_mut(channel_idx) else { continue };
            let replace = match slot {
                None => true,
                Some((best_millis, best_name)) => {
                    millis > *best_millis || (millis == *best_millis && name < *best_name)
                }
            };
            if replace {
                *slot = Some((millis, name));
            }
        }
        best.map(|entry| entry.map(|(_, newest)| history.join(newest)))
    }

    /// What identifies `path`'s current save; none when it cannot be read.
    pub fn source(&self, path: &Path, bundle_id: &str, created_at: Option<f64>) -> Option<Source> {
        let metadata = std::fs::metadata(path).ok()?;
        Some(Source {
            path: path.to_string_lossy().into_owned(),
            bundle_id: bundle_id.to_string(),
            size: metadata.len(),
            modified_at: metadata.modified().map(seconds).unwrap_or(0.0),
            created_at,
        })
    }

    /// Whether `path` is exactly one of the files a run of some classic
    /// channel reads (its session file, `-previous` copy or newest archive),
    /// a regular file, not a link, in classic's own folder. A caller may
    /// only ever name these for a backup or a resume.
    pub fn is_session_file(&self, path: &Path) -> bool {
        if !is_regular(path) {
            return false;
        }
        let folder = self.folder();
        let Some(parent) = path.parent().and_then(|parent| parent.canonicalize().ok()) else {
            return false;
        };
        let in_root = folder.canonicalize().is_ok_and(|allowed| allowed == parent);
        if in_root
            && CHANNELS
                .iter()
                .any(|channel| self.primary(channel) == path || self.previous(channel) == path)
        {
            return true;
        }
        let in_history =
            folder.join("session-history").canonicalize().is_ok_and(|allowed| allowed == parent);
        if !in_root && !in_history {
            return false;
        }
        if in_history {
            return self.scan_all_archives().iter().flatten().any(|archive| archive == path);
        }
        false
    }

    fn folder(&self) -> PathBuf {
        self.support.join("cmux")
    }

    fn primary(&self, channel: &str) -> PathBuf {
        self.folder().join(format!("session-{channel}.json"))
    }

    fn previous(&self, channel: &str) -> PathBuf {
        self.folder().join(format!("session-{channel}-previous.json"))
    }
}

/// Whether classic cmux is running now, so it may still save.
///
/// Classic writes a launch sentinel, `<state>/lifecycle/<bundle id>/running.sentinel`
/// (`pid=<n>`), when it launches and removes it at the end of a clean quit. No
/// sentinel means classic quit: the update relaunch starts cmux NEXT seconds
/// after classic's quit save, and that save migrates. A sentinel whose pid is
/// alive (and started before the sentinel was written) is a classic that runs,
/// however long ago it last saved: it saves only when its session changes, so an
/// idle classic can go minutes without one. A pid that is gone, or now names a
/// process started later, is a classic that crashed. A sentinel without a pid
/// counts only with a save newer than [`RunningProbe::QUIET_SECONDS`]. No process
/// scan.
#[derive(Debug, Clone)]
pub struct RunningProbe {
    /// Classic's state folder, holding `lifecycle/`.
    pub state_root: PathBuf,
}

impl RunningProbe {
    /// How long after its last save a classic that left its sentinel still counts as running.
    pub const QUIET_SECONDS: f64 = 90.0;

    /// Classic's state folder: `$XDG_STATE_HOME/cmux` when set, else `<home>/.local/state/cmux`.
    pub fn default_state_root(home: &Path, xdg_state_home: Option<&str>) -> PathBuf {
        match xdg_state_home.map(str::trim).filter(|xdg| !xdg.is_empty()) {
            Some(xdg) => {
                let expanded = match xdg.strip_prefix('~') {
                    Some(rest) if rest.is_empty() || rest.starts_with('/') => {
                        home.join(rest.trim_start_matches('/'))
                    }
                    _ => PathBuf::from(xdg),
                };
                expanded.join("cmux")
            }
            None => home.join(".local/state/cmux"),
        }
    }

    /// The sentinel classic of `channel` (a bundle id) keeps while it runs.
    pub fn sentinel(&self, channel: &str) -> PathBuf {
        self.state_root.join("lifecycle").join(channel).join("running.sentinel")
    }

    /// Whether the classic that wrote `source` is running at `now` (seconds
    /// since 1970), by its launch sentinel: its pid alive, or a recent save.
    ///
    /// A sentinel that names a pid is decided by that pid alone: classic runs only while a process of this user
    /// with that pid started before the sentinel was written. A crash or a kill during an update leaves the
    /// sentinel, and its pid can later name an unrelated process (or this app after the update relaunch): taking
    /// that for classic skipped the migration with "quit classic" on every launch while that process lived.
    pub fn is_running(&self, source: &Source, now: f64) -> bool {
        let path = self.sentinel(&source.bundle_id);
        let Ok(sentinel) = std::fs::read_to_string(&path) else {
            return false;
        };
        match Self::sentinel_pid(&sentinel) {
            Some(pid) => {
                let written = std::fs::metadata(&path).and_then(|meta| meta.modified()).ok();
                Self::is_alive(pid) && written.is_some_and(|written| Self::started_by(pid, written))
            }
            None => now - source.modified_at < Self::QUIET_SECONDS,
        }
    }

    /// Whether `pid` started no later than `written` (with a little clock slack): a process started after the
    /// sentinel was written is not the classic that wrote it.
    #[cfg(target_os = "macos")]
    fn started_by(pid: u32, written: SystemTime) -> bool {
        let Ok(pid) = libc::c_int::try_from(pid) else { return false };
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        // SAFETY: `info` is a zeroed proc_bsdinfo of `size` bytes, as PROC_PIDTBSDINFO fills.
        let filled = unsafe {
            libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size)
        };
        if filled != size {
            return false;
        }
        let started = UNIX_EPOCH + std::time::Duration::from_secs(info.pbi_start_tvsec);
        started <= written + std::time::Duration::from_secs(2)
    }

    #[cfg(not(target_os = "macos"))]
    fn started_by(_pid: u32, _written: SystemTime) -> bool {
        true
    }

    /// The `pid=<n>` line of a sentinel.
    fn sentinel_pid(sentinel: &str) -> Option<u32> {
        sentinel
            .lines()
            .find_map(|line| line.trim().strip_prefix("pid=")?.trim().parse().ok())
            .filter(|pid| *pid > 1)
    }

    /// Whether `pid` names a live process of this user: `kill(pid, 0)` succeeds. Another user's process
    /// (refused with EPERM) is never this user's classic.
    #[cfg(unix)]
    fn is_alive(pid: u32) -> bool {
        let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
        // SAFETY: signal 0 performs only the existence and permission check.
        unsafe { libc::kill(pid, 0) == 0 }
    }

    #[cfg(not(unix))]
    fn is_alive(_pid: u32) -> bool {
        false
    }

    /// The lock files classic of `channel` (a bundle id) holds while it
    /// listens, for this user: [`RunningProbe::lock_paths_for`] with the
    /// process's uid.
    pub fn lock_paths(channel: &str, home: &Path, tmp: &Path) -> Vec<PathBuf> {
        #[cfg(unix)]
        // SAFETY: getuid has no preconditions.
        let uid = unsafe { libc::getuid() };
        #[cfg(not(unix))]
        let uid = 0;
        Self::lock_paths_for(channel, home, tmp, uid)
    }

    /// The lock files classic of `channel` holds while it listens:
    /// `<socket>.lock` beside `~/.local/state/cmux/cmux[-<channel>].sock`, then
    /// beside the `/tmp` one (`tmp`), each also in the per-user form
    /// `cmux[-<channel>]-<uid>.sock` that classic stable listens on. cmux NEXT
    /// uses the same socket names but never takes these locks.
    pub fn lock_paths_for(channel: &str, home: &Path, tmp: &Path, uid: u32) -> Vec<PathBuf> {
        let suffix = match channel {
            "com.cmuxterm.app.nightly" => "-nightly",
            "com.cmuxterm.app.rc" => "-rc",
            "com.cmuxterm.app.staging" => "-staging",
            _ => "",
        };
        let state = home.join(".local/state/cmux");
        let names = [format!("cmux{suffix}.sock.lock"), format!("cmux{suffix}-{uid}.sock.lock")];
        let mut paths: Vec<PathBuf> = names.iter().map(|name| state.join(name)).collect();
        paths.extend(names.iter().map(|name| tmp.join(name)));
        paths
    }

    /// Whether a process holds the `flock` on `path`, asked without
    /// blocking. A missing file, one another user owns, or a free lock is
    /// not held; a free lock is taken shared for an instant and let go.
    #[cfg(unix)]
    pub fn is_lock_held(path: &Path) -> bool {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        let Ok(file) = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
        else {
            return false;
        };
        // SAFETY: getuid has no preconditions.
        let me = unsafe { libc::getuid() };
        if !file.metadata().is_ok_and(|info| info.uid() == me) {
            return false;
        }
        cmux_file_lock::FileLock::held_elsewhere(&file, cmux_file_lock::Kind::Shared)
            .unwrap_or(false)
    }

    /// Never held where there is no `flock`.
    #[cfg(not(unix))]
    pub fn is_lock_held(_path: &Path) -> bool {
        false
    }

    /// Whether the classic that saved `source` is open and may still save:
    /// it holds a lock beside its control socket, or its launch sentinel and
    /// a recent save say so. Classic builds older than the sentinel write
    /// none, which is why the lock is asked too.
    pub fn is_open(&self, source: &Source, home: &Path, tmp: &Path, now: f64) -> bool {
        Self::lock_paths(&source.bundle_id, home, tmp).iter().any(|path| Self::is_lock_held(path))
            || self.is_running(source, now)
    }
}

#[cfg(test)]
#[path = "source_tests.rs"]
mod tests;
