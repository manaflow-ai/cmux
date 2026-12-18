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
        let mut saved: Vec<(&'static str, SystemTime, isize)> = CHANNELS
            .iter()
            .enumerate()
            .filter_map(|(index, channel)| {
                let date = modified(&self.primary(channel))
                    .or_else(|| modified(&self.previous(channel)))
                    .or_else(|| modified(&self.newest_archive(channel)?))?;
                let rank = if Some(*channel) == own { -1 } else { index as isize };
                Some((*channel, date, rank))
            })
            .collect();
        saved.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
        saved.into_iter().map(|(channel, _, _)| channel).collect()
    }

    /// [`Finder::candidates`] of every channel in
    /// [`Finder::channels_by_recency`] order: a reader that cannot decode
    /// the newest channel's files goes on to the next.
    pub fn all_candidates(&self) -> Vec<(PathBuf, String)> {
        self.channels_by_recency()
            .into_iter()
            .flat_map(|channel| self.candidates(Some(channel)))
            .collect()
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
                if index == CHANNELS.len() * 2 {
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

    /// `channel`'s newest `session-history` archive.
    fn newest_archive(&self, channel: &str) -> Option<PathBuf> {
        let history = self.folder().join("session-history");
        let prefix = format!("session-{channel}-");
        // `session-<bundle>-<millis>-w..-p...json`; a longer bundle id (nightly vs stable) is another channel.
        let mut archived: Vec<(u64, String)> = std::fs::read_dir(&history)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name().into_string().ok()?;
                let rest = name.strip_prefix(&prefix)?;
                if !name.ends_with(".json") || !rest.starts_with(|c: char| c.is_ascii_digit()) {
                    return None;
                }
                let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
                Some((digits.parse().unwrap_or(0), name))
            })
            .collect();
        archived.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        archived.into_iter().next().map(|(_, newest)| history.join(newest))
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
        let in_folder = [folder.clone(), folder.join("session-history")]
            .iter()
            .any(|allowed| allowed.canonicalize().is_ok_and(|allowed| allowed == parent));
        in_folder
            && CHANNELS
                .iter()
                .any(|channel| self.candidates(Some(channel)).iter().any(|(file, _)| file == path))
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
