//! Each cmux window's last committed frame, kept on disk for the next
//! launch's first frame (stage 0 of cmuxterm-hq
//! `docs/design/launch-shell-first.md`: "The image is the window's last
//! committed frame, kept per window and capped by size").
//!
//! The macOS app captures a window and encodes it as PNG; everything else is
//! here: where a window's image lives, its atomic publish, the caps, pruning,
//! when a capture is due ([`schedule`]), and whether a page's cached image may fill its region of
//! a capture ([`region`]).
//!
//! # Files
//!
//! One folder (the app passes it: `Application Support/<bundle id>/launch-images/`,
//! beside the launch record). A window's image is
//! `<window key>.<generation>.png`:
//!
//! - the window key is the window id when it is 1 to 64 of `[A-Za-z0-9_-]`, else
//!   `w-` and the id's 64-bit FNV-1a in hex ([`window_key`]);
//! - the generation is a `u64`, strictly greater than every generation the
//!   window had in the folder, and at least the publish's wall-clock
//!   nanoseconds, so a name is never reused for different bytes.
//!
//! A published path never changes: [`Store::publish`] writes a hidden
//! `.tmp` file, syncs it, renames it to a new name and syncs the folder. The
//! launch record names that path with the pixel size read from the same bytes,
//! so the record and the image always describe the same frame.
//!
//! Publishes in one folder (threads or processes) take turns on its hidden
//! [`LOCK_NAME`] file for the naming, link and caps, never the write: a publish's
//! image is its window's newest when it links, and no other publish's caps can
//! remove it before the record names it.
//!
//! # Caps
//!
//! [`Caps`]: an image over `max_image_bytes` is refused (the window keeps its
//! previous image); each window keeps its newest `keep_per_window` images (the
//! one the current launch record names survives until the next publish after
//! it); at most `max_windows` windows keep images (the least recently published
//! go first). A closed window's images go at once ([`Store::remove_window`]);
//! [`Store::prune`] keeps only the given live windows and drops stray `.tmp`
//! files.
//!
//! # No image is valid
//!
//! [`Store::current`] returns `None` for a missing, oversized, truncated or
//! non-PNG file: the launch then draws its empty first frame. Nothing here is
//! an error at launch.

pub mod ffi;
mod png;
pub mod region;
pub mod schedule;

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub use png::png_pixel_size;

/// The image file's extension.
pub const EXTENSION: &str = "png";
/// The suffix of a file being written ([`Store::publish`]); never read, removed by [`Store::prune`].
pub const TMP_SUFFIX: &str = ".tmp";
/// How old a `.tmp` file or another window's image must be before [`Store::prune`] removes it, so a
/// prune never takes a publish in progress or a window that opened after its live list was read.
pub const PRUNE_GRACE: Duration = Duration::from_millis(ffi::CMUX_LAUNCH_IMAGE_PRUNE_GRACE_MS);
/// How many generations a publish tries when another publish took its name.
const PUBLISH_ATTEMPTS: u64 = 8;
/// The hidden file a publish holds an exclusive lock on while it names, links and caps, so
/// concurrent publishes (threads or processes) never prune a path another one is returning.
/// Never parsed as an image and never pruned.
pub const LOCK_NAME: &str = ".publish.lock";

/// The longest window id used as its own key.
pub const MAX_PLAIN_KEY: usize = 64;
/// The longest path the launch record carries (`cmux_launch_record.h`: image paths of 1025 bytes or
/// more are refused), less its NUL.
pub const MAX_PATH_BYTES: usize = 1024;

/// The store's limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Caps {
    /// A larger encoded image is refused at publish and ignored at read.
    pub max_image_bytes: u64,
    /// At most this many windows keep images.
    pub max_windows: usize,
    /// Each window keeps its newest this many images (at least 1).
    pub keep_per_window: usize,
}

impl Default for Caps {
    /// 8 MiB per image (a 5K window's PNG is 2 to 6 MiB), 16 windows, 2 per window: at most 256 MiB
    /// in the worst case, about 2 to 12 MiB for one window in practice.
    fn default() -> Self {
        Self { max_image_bytes: 8_388_608, max_windows: 16, keep_per_window: 2 }
    }
}

/// A window's published image.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub path: PathBuf,
    pub generation: u64,
    pub pixel_width: u32,
    pub pixel_height: u32,
    pub bytes: u64,
}

/// Why a publish wrote nothing (the window's previous image stays).
#[derive(Debug)]
pub enum PublishError {
    /// The window id is empty.
    EmptyWindowId,
    /// The bytes are not a PNG with a nonzero size.
    NotPng,
    /// The image is over [`Caps::max_image_bytes`].
    TooLarge { bytes: u64, cap: u64 },
    /// The path would be over [`MAX_PATH_BYTES`].
    PathTooLong,
    /// The write, sync or rename failed.
    Io(io::Error),
}

impl std::fmt::Display for PublishError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::EmptyWindowId => write!(f, "empty window id"),
            Self::NotPng => write!(f, "not a PNG with a nonzero size"),
            Self::TooLarge { bytes, cap } => {
                write!(f, "image is {bytes} bytes, over the {cap} byte cap")
            }
            Self::PathTooLong => write!(f, "image path over {MAX_PATH_BYTES} bytes"),
            Self::Io(error) => write!(f, "{error}"),
        }
    }
}

impl std::error::Error for PublishError {}

impl From<io::Error> for PublishError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

#[inline]
const fn is_plain_key_byte(b: u8) -> bool {
    ((b | 0x20).wrapping_sub(b'a') < 26) | (b.wrapping_sub(b'0') < 10) | (b == b'_') | (b == b'-')
}

#[inline]
fn is_plain_window_id(window_id: &str) -> bool {
    let bytes = window_id.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= MAX_PLAIN_KEY
        && bytes.iter().fold(true, |ok, &b| ok & is_plain_key_byte(b))
}

#[inline]
const fn hex_nibble(n: u8) -> u8 {
    if n < 10 { b'0'.wrapping_add(n) } else { b'a'.wrapping_add(n.wrapping_sub(10)) }
}

#[inline]
fn hashed_window_key(window_id: &str) -> String {
    let digest = window_id
        .bytes()
        .fold(0xcbf2_9ce4_8422_2325_u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3));
    let [b0, b1, b2, b3, b4, b5, b6, b7] = digest.to_be_bytes();
    let buf = [
        b'w',
        b'-',
        hex_nibble(b0 >> 4),
        hex_nibble(b0 & 0x0f),
        hex_nibble(b1 >> 4),
        hex_nibble(b1 & 0x0f),
        hex_nibble(b2 >> 4),
        hex_nibble(b2 & 0x0f),
        hex_nibble(b3 >> 4),
        hex_nibble(b3 & 0x0f),
        hex_nibble(b4 >> 4),
        hex_nibble(b4 & 0x0f),
        hex_nibble(b5 >> 4),
        hex_nibble(b5 & 0x0f),
        hex_nibble(b6 >> 4),
        hex_nibble(b6 & 0x0f),
        hex_nibble(b7 >> 4),
        hex_nibble(b7 & 0x0f),
    ];
    String::from_utf8(buf.to_vec()).unwrap_or_default()
}

#[inline]
fn window_key_cow(window_id: &str) -> Cow<'_, str> {
    if is_plain_window_id(window_id) {
        Cow::Borrowed(window_id)
    } else {
        Cow::Owned(hashed_window_key(window_id))
    }
}

/// The file-safe key of `window_id`: the id itself when it is 1 to [`MAX_PLAIN_KEY`] of
/// `[A-Za-z0-9_-]`, else `w-` and its FNV-1a 64 in hex. Never contains a `.`.
#[inline]
pub fn window_key(window_id: &str) -> String {
    if is_plain_window_id(window_id) { window_id.to_owned() } else { hashed_window_key(window_id) }
}

/// A file name of the store split into its key and generation; `None` for any other name
/// (`.tmp` files included).
#[inline]
fn parse_ascii_u64(s: &str) -> Option<u64> {
    if s.is_empty() {
        return None;
    }
    let mut acc = 0_u64;
    for b in s.bytes() {
        let d = b.wrapping_sub(b'0');
        if d > 9 {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(u64::from(d))?;
    }
    Some(acc)
}

fn parse_name(name: &str) -> Option<(&str, u64)> {
    let stem = name.strip_suffix(EXTENSION)?.strip_suffix('.')?;
    let (key, generation) = stem.rsplit_once('.')?;
    if key.is_empty() || key.starts_with('.') {
        return None;
    }
    Some((key, parse_ascii_u64(generation)?))
}

/// One window's files in the folder, newest first. `key_len` indexes the key prefix inside `name`.
struct Entry {
    key_len: usize,
    generation: u64,
    name: String,
}

impl Entry {
    #[inline]
    fn key(&self) -> &str {
        self.name.get(..self.key_len).unwrap_or("")
    }
}

/// The folder of the windows' images.
#[derive(Debug, Clone)]
pub struct Store {
    dir: PathBuf,
    caps: Caps,
}

impl Store {
    pub fn new(dir: impl Into<PathBuf>, caps: Caps) -> Self {
        let keep_per_window = caps.keep_per_window.max(1);
        let max_windows = caps.max_windows.max(1);
        Self { dir: dir.into(), caps: Caps { keep_per_window, max_windows, ..caps } }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn caps(&self) -> Caps {
        self.caps
    }

    /// Every image file in the folder, newest first; empty when the folder is missing.
    fn entries(&self) -> Vec<Entry> {
        let Ok(read) = fs::read_dir(&self.dir) else { return Vec::new() };
        let mut entries: Vec<Entry> = read
            .filter_map(Result::ok)
            .filter_map(|e| e.file_name().into_string().ok())
            .filter_map(|name| {
                let (key, generation) = parse_name(&name)?;
                let key_len = key.len();
                Some(Entry { key_len, generation, name })
            })
            .collect();
        entries.sort_unstable_by(|a, b| {
            b.generation.cmp(&a.generation).then_with(|| a.name.cmp(&b.name))
        });
        entries
    }

    /// Only image files belonging to `target_key`, newest first.
    fn entries_for_key(&self, target_key: &str) -> Vec<Entry> {
        let Ok(read) = fs::read_dir(&self.dir) else { return Vec::new() };
        let mut entries = Vec::new();
        for item in read.filter_map(Result::ok) {
            let Ok(name) = item.file_name().into_string() else { continue };
            if let Some((key, generation)) = parse_name(&name)
                && key == target_key
            {
                let key_len = key.len();
                entries.push(Entry { key_len, generation, name });
            }
        }
        entries.sort_unstable_by(|a, b| {
            b.generation.cmp(&a.generation).then_with(|| a.name.cmp(&b.name))
        });
        entries
    }

    /// Highest generation currently on disk for `target_key`, without allocating or sorting.
    fn newest_generation(&self, target_key: &str) -> u64 {
        let Ok(read) = fs::read_dir(&self.dir) else { return 0 };
        let mut newest = 0u64;
        for item in read.filter_map(Result::ok) {
            let Ok(name) = item.file_name().into_string() else { continue };
            if let Some((key, generation)) = parse_name(&name)
                && key == target_key
                && generation > newest
            {
                newest = generation;
            }
        }
        newest
    }

    /// Writes `png` as `window_id`'s newest image and returns it, then drops what the caps no longer
    /// keep. The bytes are checked first (a PNG with a nonzero size, within
    /// [`Caps::max_image_bytes`]); a refused or failed publish leaves the window's images as they were.
    pub fn publish(&self, window_id: &str, png: &[u8]) -> Result<Image, PublishError> {
        self.publish_at(window_id, png, now_nanos())
    }

    /// [`Self::publish`] with the clock's nanoseconds given (tests).
    pub fn publish_at(
        &self,
        window_id: &str,
        png: &[u8],
        now_nanos: u64,
    ) -> Result<Image, PublishError> {
        self.publish_with(window_id, png, now_nanos, |_| {})
    }

    /// [`Self::publish_at`] that calls `before_return` with the published path after the caps ran,
    /// just before it returns and unlocks (tests).
    fn publish_with(
        &self,
        window_id: &str,
        png: &[u8],
        now_nanos: u64,
        before_return: impl FnOnce(&Path),
    ) -> Result<Image, PublishError> {
        if window_id.is_empty() {
            return Err(PublishError::EmptyWindowId);
        }
        let bytes = png.len() as u64;
        if bytes > self.caps.max_image_bytes {
            return Err(PublishError::TooLarge { bytes, cap: self.caps.max_image_bytes });
        }
        let (pixel_width, pixel_height) = png_pixel_size(png).ok_or(PublishError::NotPng)?;
        let key = window_key_cow(window_id);
        let longest = self.dir.join(format!("{key}.{}.{EXTENSION}", u64::MAX));
        if longest.as_os_str().len() > MAX_PATH_BYTES {
            return Err(PublishError::PathTooLong);
        }
        // The window's newest image already holds these bytes (an idle window recaptured with
        // nothing changed): the new name links that file, so the publish keeps its generation and
        // recency but writes and syncs no image data (goal idle-gpu-disk).
        let same = self
            .current_for_key(&key)
            .filter(|image| image.bytes == bytes)
            .filter(|image| fs::read(&image.path).is_ok_and(|held| held == png))
            .map(|image| image.path);
        fs::create_dir_all(&self.dir)?;
        static NONCE: AtomicU64 = AtomicU64::new(0);
        let nonce = NONCE.fetch_add(1, Ordering::Relaxed);
        let tmp = self.dir.join(format!(".{key}.{}.{nonce}{TMP_SUFFIX}", std::process::id()));
        let source = match same {
            Some(path) => path,
            None => {
                if let Err(error) = write_synced(&tmp, png) {
                    let _ = fs::remove_file(&tmp);
                    return Err(error.into());
                }
                tmp.clone()
            }
        };
        // Naming, linking and capping run under the folder's lock (the costly write above does
        // not), so this publish's generation is the newest its window has when it links, and no
        // other publish's caps run between that link and the return.
        let _lock = match self.lock() {
            Ok(lock) => lock,
            Err(error) => {
                let _ = fs::remove_file(&tmp);
                return Err(error.into());
            }
        };
        let newest = self.newest_generation(&key);
        let first = now_nanos.max(newest.saturating_add(1));
        // A hard link never replaces: a name another publish took is skipped, so a published path
        // never gets other bytes.
        let mut published = None;
        let mut last_error = None;
        for offset in 0..PUBLISH_ATTEMPTS {
            let generation = first.saturating_add(offset);
            let name = format!("{key}.{generation}.{EXTENSION}");
            let path = self.dir.join(&name);
            match fs::hard_link(&source, &path) {
                Ok(()) => {
                    published = Some((generation, name, path));
                    break;
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                    last_error = Some(error);
                }
                Err(error) => {
                    last_error = Some(error);
                    break;
                }
            }
        }
        let _ = fs::remove_file(&tmp);
        let Some((generation, name, path)) = published else {
            return Err(last_error.unwrap_or_else(|| io::Error::other("no free name")).into());
        };
        // The rename is durable once the folder is synced; a failure here only risks the newest
        // image after a power loss, which reads as the previous one or none.
        let _ = File::open(&self.dir).and_then(|dir| dir.sync_all());
        self.enforce_caps(&key, &name);
        before_return(&path);
        Ok(Image { path, generation, pixel_width, pixel_height, bytes })
    }

    /// Takes the folder's exclusive publish lock ([`LOCK_NAME`]); it is released when the file
    /// drops.
    fn lock(&self) -> io::Result<File> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.dir.join(LOCK_NAME))?;
        file.lock()?;
        Ok(file)
    }

    /// Drops each window's images past [`Caps::keep_per_window`], then whole windows past
    /// [`Caps::max_windows`] (least recently published first, never `just_published`). The file
    /// `published_name` (the image the caller is about to return) is never removed.
    fn enforce_caps(&self, just_published: &str, published_name: &str) {
        let entries = self.entries();
        let has_published = entries.iter().any(|e| e.key() == just_published);
        let keep_others = self.caps.max_windows.saturating_sub(usize::from(has_published));
        // Tracks per-window `(kept_count, evicted)` in a single newest-first pass: the first time
        // a window appears establishes its recency rank.
        let mut windows: HashMap<&str, (usize, bool)> =
            HashMap::with_capacity(self.caps.max_windows.saturating_add(4));
        let mut other_windows_seen = 0usize;
        for entry in &entries {
            let key = entry.key();
            let (count, evicted) = windows.entry(key).or_insert_with(|| {
                if key == just_published {
                    (0, false)
                } else {
                    let evict = other_windows_seen >= keep_others;
                    other_windows_seen = other_windows_seen.saturating_add(1);
                    (0, evict)
                }
            });
            *count = count.saturating_add(1);
            if (*evicted || *count > self.caps.keep_per_window) && entry.name != published_name {
                let _ = fs::remove_file(self.dir.join(&entry.name));
            }
        }
    }

    /// `window_id`'s newest readable image, or `None` (no image: the launch's empty first frame).
    /// Reads at most the PNG header of each candidate, never the whole file.
    pub fn current(&self, window_id: &str) -> Option<Image> {
        if window_id.is_empty() {
            return None;
        }
        let key = window_key_cow(window_id);
        self.current_for_key(&key)
    }

    fn current_for_key(&self, key: &str) -> Option<Image> {
        self.entries_for_key(key).into_iter().find_map(|e| self.read_image(&e))
    }

    fn read_image(&self, entry: &Entry) -> Option<Image> {
        let path = self.dir.join(&entry.name);
        let mut file = File::open(&path).ok()?;
        let meta = file.metadata().ok()?;
        if !meta.is_file() || meta.len() > self.caps.max_image_bytes {
            return None;
        }
        let mut header = [0_u8; png::HEADER_BYTES];
        io::Read::read_exact(&mut file, &mut header).ok()?;
        let (pixel_width, pixel_height) = png_pixel_size(&header)?;
        Some(Image {
            path,
            generation: entry.generation,
            pixel_width,
            pixel_height,
            bytes: meta.len(),
        })
    }

    /// Removes every image of `window_id` (the window closed). Returns how many files went.
    pub fn remove_window(&self, window_id: &str) -> usize {
        if window_id.is_empty() {
            return 0;
        }
        let key = window_key_cow(window_id);
        let Ok(read) = fs::read_dir(&self.dir) else { return 0 };
        let mut removed = 0usize;
        for item in read.filter_map(Result::ok) {
            let Ok(name) = item.file_name().into_string() else { continue };
            if parse_name(&name).is_some_and(|(k, _)| k == key.as_ref())
                && fs::remove_file(self.dir.join(&name)).is_ok()
            {
                removed = removed.saturating_add(1);
            }
        }
        removed
    }

    /// Keeps only the images of `live` windows and removes `.tmp` files (a publish a crash cut
    /// short), each only once older than [`PRUNE_GRACE`]. Files the store did not name are left
    /// alone. Returns how many files went.
    pub fn prune<S: AsRef<str>>(&self, live: &[S]) -> usize {
        self.prune_older_than(live, PRUNE_GRACE)
    }

    /// [`Self::prune`] with the age a file must reach given (tests pass zero).
    pub fn prune_older_than<S: AsRef<str>>(&self, live: &[S], grace: Duration) -> usize {
        let mut live_keys: HashSet<Cow<'_, str>> = HashSet::with_capacity(live.len());
        for id in live {
            live_keys.insert(window_key_cow(id.as_ref()));
        }
        let Ok(read) = fs::read_dir(&self.dir) else { return 0 };
        let mut removed: usize = 0;
        for name in read.filter_map(Result::ok).filter_map(|e| e.file_name().into_string().ok()) {
            let stale = match parse_name(&name) {
                Some((key, _)) => !live_keys.contains(key),
                None => name.starts_with('.') && name.ends_with(TMP_SUFFIX),
            };
            if !stale {
                continue;
            }
            let path = self.dir.join(&name);
            let old = fs::metadata(&path)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.elapsed().ok())
                .is_some_and(|age| age >= grace);
            if old && fs::remove_file(&path).is_ok() {
                removed = removed.saturating_add(1_usize);
            }
        }
        removed
    }
}

fn write_synced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
    }
    file.write_all(bytes)?;
    file.sync_all()
}

fn now_nanos() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_nanos()).unwrap_or(u64::MAX))
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
