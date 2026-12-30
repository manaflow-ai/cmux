//! The phone's own read-first store: what a surface last showed, kept on the phone so the next
//! cold launch draws it at once and the Mac's answer only refreshes it (Leo, 2026-11-22: "being
//! able to sync up my phone reading from mac but also from what the phone itself is storing").
//!
//! One directory, one file per key. A key is the account (or team) the data belongs to, the
//! device it came from (a Mac id) and the surface's kind (`agent_chats`; later Home rows and
//! terminal frames). The value is opaque bytes the app encodes; the store never reads them.
//!
//! Bounded and constant cost: a value larger than [`ReadStoreLimits::max_value_bytes`] is
//! refused (a surface keeps only its first screen), and past [`ReadStoreLimits::max_entries`]
//! files the ones written longest ago leave. A write is atomic (a temp file, fsync, rename), so
//! a crash leaves the old value or the new one, never half of one. A file whose header names
//! another key (a hash collision) or that does not parse reads as nothing.
//!
//! This is the one module of the crate that does I/O: plain `std::fs` on the directory it is
//! given, no threads, no runtime. The app picks the directory (on iOS: Application Support,
//! excluded from backups, readable after first unlock) and clears it on sign-out
//! ([`ReadStore::remove_all`]).

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;

/// The first bytes of every entry file (and its format version).
const MAGIC: &[u8] = b"cmux-read/1\n";
const ENTRY_EXTENSION: &str = "entry";
const ENTRY_MARKER: &str = ".entry.";
const TEMP_EXTENSION: &str = "tmp";

/// Who and what one entry is: the account or team, the device the data came from and the
/// surface's kind.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ReadKey {
    /// The account (or team) the data belongs to: another account never reads it.
    pub scope: String,
    /// The device the data came from (a Mac id).
    pub device: String,
    /// The surface (`agent_chats`).
    pub kind: String,
}

impl ReadKey {
    pub fn new(
        scope: impl Into<String>,
        device: impl Into<String>,
        kind: impl Into<String>,
    ) -> Self {
        Self { scope: scope.into(), device: device.into(), kind: kind.into() }
    }

    fn encoded_len(&self) -> usize {
        12usize
            .saturating_add(self.scope.len())
            .saturating_add(self.device.len())
            .saturating_add(self.kind.len())
    }

    /// Appends the header bytes (each field's u32 LE length and bytes) into `out`.
    fn encode_into(&self, out: &mut Vec<u8>) {
        for field in [&self.scope, &self.device, &self.kind] {
            let len = u32::try_from(field.len()).unwrap_or(u32::MAX);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(field.as_bytes());
        }
    }

    /// Strips the encoded header for `self` from `bytes` without allocating.
    fn strip_header<'a>(&self, mut bytes: &'a [u8]) -> Option<&'a [u8]> {
        for field in [&self.scope, &self.device, &self.kind] {
            let len = u32::try_from(field.len()).unwrap_or(u32::MAX);
            bytes = bytes.strip_prefix(&len.to_le_bytes())?;
            bytes = bytes.strip_prefix(field.as_bytes())?;
        }
        Some(bytes)
    }

    /// The entry's file name in a fixed stack buffer (`<16-hex>.entry`): a stable hash of the
    /// key (FNV-1a 64), so no account or Mac id shows in a file name and lookups avoid heap
    /// formatting.
    fn file_name_buf(&self) -> [u8; 22] {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        let mut feed = |slice: &[u8]| {
            for &byte in slice {
                hash ^= u64::from(byte);
                hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
            }
        };
        for field in [&self.scope, &self.device, &self.kind] {
            let len = u32::try_from(field.len()).unwrap_or(u32::MAX);
            feed(&len.to_le_bytes());
            feed(field.as_bytes());
        }
        let mut buf = *b"0000000000000000.entry";
        for (dst, byte) in buf.chunks_exact_mut(2).zip(hash.to_be_bytes()) {
            if let [hi, lo] = dst {
                *hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
                *lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
            }
        }
        buf
    }
}

/// How much the store keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadStoreLimits {
    /// Entries kept; past it the ones written longest ago leave.
    pub max_entries: usize,
    /// The largest value kept; a larger one is refused.
    pub max_value_bytes: usize,
}

impl Default for ReadStoreLimits {
    /// 64 entries of at most 256 KiB: a few accounts' Macs and surfaces, 16 MiB at the very most.
    fn default() -> Self {
        Self { max_entries: 64, max_value_bytes: 256 * 1024 }
    }
}

/// Why a write was refused.
#[derive(Debug)]
pub enum ReadStoreError {
    /// The value is larger than [`ReadStoreLimits::max_value_bytes`].
    TooLarge {
        size: usize,
        limit: usize,
    },
    Io(io::Error),
}

impl std::fmt::Display for ReadStoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooLarge { size, limit } => {
                write!(f, "value of {size} bytes is over the {limit} byte limit")
            }
            Self::Io(error) => write!(f, "{error}"),
        }
    }
}

impl std::error::Error for ReadStoreError {}

impl From<io::Error> for ReadStoreError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

/// The store on one directory. Calls from several threads take turns.
#[derive(Debug)]
pub struct ReadStore {
    directory: PathBuf,
    limits: ReadStoreLimits,
    /// Writes, removals and eviction take turns (reads need no lock: a rename is atomic).
    lock: Mutex<()>,
}

impl ReadStore {
    /// The store on `directory`, created if missing.
    pub fn open(directory: impl Into<PathBuf>, limits: ReadStoreLimits) -> io::Result<Self> {
        let directory = directory.into();
        fs::create_dir_all(&directory)?;
        Ok(Self { directory, limits, lock: Mutex::new(()) })
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    pub fn limits(&self) -> ReadStoreLimits {
        self.limits
    }

    /// The value kept for `key`, if any. A missing, unreadable or foreign file reads as nothing.
    pub fn get(&self, key: &ReadKey) -> Option<Vec<u8>> {
        let name_buf = key.file_name_buf();
        let name = std::str::from_utf8(&name_buf).ok()?;
        let mut bytes = fs::read(self.directory.join(name)).ok()?;
        let header_len = {
            let rest = bytes.strip_prefix(MAGIC)?;
            let value = key.strip_header(rest)?;
            // A file larger than the limit was not written by this store's rules: nothing.
            if value.len() > self.limits.max_value_bytes {
                return None;
            }
            bytes.len().saturating_sub(value.len())
        };
        let value_len = bytes.len().saturating_sub(header_len);
        bytes.copy_within(header_len.., 0);
        bytes.truncate(value_len);
        Some(bytes)
    }

    /// Keeps `value` for `key`, replacing what was there, atomically. Past the entry limit the
    /// entries written longest ago leave.
    pub fn put(&self, key: &ReadKey, value: &[u8]) -> Result<(), ReadStoreError> {
        if value.len() > self.limits.max_value_bytes {
            return Err(ReadStoreError::TooLarge {
                size: value.len(),
                limit: self.limits.max_value_bytes,
            });
        }
        let _turn = self.lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // Signed out (remove_all) or deleted by the system: start the directory again.
        fs::create_dir_all(&self.directory)?;
        let name_buf = key.file_name_buf();
        let name = std::str::from_utf8(&name_buf).unwrap_or("0000000000000000.entry");
        let target = self.directory.join(name);
        let (tmp_buf, tmp_len) = temp_name_buf(&name_buf);
        let tmp_name = std::str::from_utf8(tmp_buf.get(..tmp_len).unwrap_or_default())
            .unwrap_or("0000000000000000.entry.tmp");
        let temp = self.directory.join(tmp_name);
        let mut buf = Vec::with_capacity(
            MAGIC.len().saturating_add(key.encoded_len()).saturating_add(value.len()),
        );
        buf.extend_from_slice(MAGIC);
        key.encode_into(&mut buf);
        buf.extend_from_slice(value);
        let written = (|| -> io::Result<()> {
            let mut file = fs::File::create(&temp)?;
            file.write_all(&buf)?;
            file.sync_all()?;
            fs::rename(&temp, &target)
        })();
        if let Err(error) = written {
            let _ = fs::remove_file(&temp);
            return Err(error.into());
        }
        self.evict(name);
        Ok(())
    }

    /// Forgets `key`.
    pub fn remove(&self, key: &ReadKey) -> io::Result<()> {
        let _turn = self.lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let name_buf = key.file_name_buf();
        let name = std::str::from_utf8(&name_buf).unwrap_or("0000000000000000.entry");
        match fs::remove_file(self.directory.join(name)) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }

    /// Sign-out: every entry (and any leftover temp file) goes. Only this store's files are
    /// removed; the directory stays.
    pub fn remove_all(&self) -> io::Result<()> {
        let _turn = self.lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let entries = match fs::read_dir(&self.directory) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        };
        let mut first_error = None;
        for entry in entries.flatten() {
            let path = entry.path();
            if !is_store_file(&path) {
                continue;
            }
            if let Err(error) = fs::remove_file(&path)
                && error.kind() != io::ErrorKind::NotFound
            {
                first_error.get_or_insert(error);
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    /// The entries kept now (their count, for tests and the app's log).
    pub fn len(&self) -> usize {
        fs::read_dir(&self.directory)
            .map(|entries| {
                entries
                    .flatten()
                    .filter(|entry| has_extension(&entry.path(), ENTRY_EXTENSION))
                    .count()
            })
            .unwrap_or(0)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Past `max_entries`, removes the entries written longest ago (never `keep`, the one just
    /// written). The directory holds at most `max_entries + 1` entries, so this is constant cost.
    fn evict(&self, keep: &str) {
        let Ok(entries) = fs::read_dir(&self.directory) else { return };
        let paths: Vec<PathBuf> = entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| has_extension(path, ENTRY_EXTENSION))
            .filter(|path| path.file_name().is_some_and(|name| name != keep))
            .collect();
        // `keep` counts as one; skip `stat` syscalls completely when under the entry limit.
        let limit = self.limits.max_entries.saturating_sub(1);
        if paths.len() <= limit {
            return;
        }
        let mut kept: Vec<(SystemTime, PathBuf)> = paths
            .into_iter()
            .map(|path| {
                let modified = fs::metadata(&path)
                    .and_then(|m| m.modified())
                    .unwrap_or(SystemTime::UNIX_EPOCH);
                (modified, path)
            })
            .collect();
        kept.sort_unstable();
        let excess = kept.len().saturating_sub(limit);
        for (_, path) in kept.into_iter().take(excess) {
            let _ = fs::remove_file(path);
        }
    }
}

fn push_ascii_bytes(buf: &mut [u8], len: &mut usize, bytes: &[u8]) {
    let end = len.saturating_add(bytes.len());
    if let Some(dst) = buf.get_mut(*len..end) {
        dst.copy_from_slice(bytes);
        *len = end;
    }
}

fn push_u64_ascii(buf: &mut [u8], len: &mut usize, mut n: u64) {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = digits.get(pos..) {
        push_ascii_bytes(buf, len, slice);
    }
}

fn temp_name_buf(name: &[u8; 22]) -> ([u8; 64], usize) {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut buf = [0u8; 64];
    let mut len = 0usize;
    push_ascii_bytes(&mut buf, &mut len, name);
    push_ascii_bytes(&mut buf, &mut len, b".");
    push_u64_ascii(&mut buf, &mut len, u64::from(std::process::id()));
    push_ascii_bytes(&mut buf, &mut len, b".");
    push_u64_ascii(&mut buf, &mut len, n);
    push_ascii_bytes(&mut buf, &mut len, b".");
    push_ascii_bytes(&mut buf, &mut len, TEMP_EXTENSION.as_bytes());
    (buf, len)
}

fn has_extension(path: &Path, extension: &str) -> bool {
    path.extension().is_some_and(|ext| ext == extension)
}

fn is_store_file(path: &Path) -> bool {
    has_extension(path, ENTRY_EXTENSION)
        || (has_extension(path, TEMP_EXTENSION)
            && path.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.contains(ENTRY_MARKER)))
}
