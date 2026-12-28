//! A chat's large, rarely-changing metadata (its agent's slash commands, `availableCommands`, and
//! its tool rows, `tools.rows`) kept beside `session.json` in `session.parts.json`, written only
//! when that content changes. Every other metadata change (a composer draft keystroke, a status, a
//! title, `updatedAt`) writes `session.json` and its journal record without them, so a save costs
//! the same for a chat whose agent lists 700 KB of commands and 250 KB of tools as for one with
//! none. Before, each such save wrote the whole metadata: ~1.09 MB per draft edit on a chat with
//! many skills and MCP servers, 93% of it these two fields (disk-write reports of
//! `Hub::set_composer_draft` -> `meta_save`, 8.6 GB in a day).
//!
//! Format. A `session.json` the store writes without them says so with `metaParts` (the parts'
//! fingerprint); a reader then takes them from `session.parts.json`. A `session.json` without
//! `metaParts` (an older build's, an import's, a bundle's) is read as it is, its inline fields and
//! all, and the next save moves them out. The store's own copies elsewhere (a bundle, an export,
//! the protocol) are serialized whole: only the store's writes split.
//!
//! An older daemon reading a split `session.json` sees no commands and no tool rows (both
//! default to empty, `tools.off` and `tools.mutable` stay in `session.json`): it lists the chat,
//! and shows its slash commands and tool rows again once the agent reports them at its next
//! start. Both are caches of what the agent reports, so a crash that keeps an older parts file
//! than its `session.json` shows the older list until the agent's next report, never loses a
//! person's setting.

use super::{CompactJson, SessionMeta, SharedRows, ToolInventory, ToolRow};
use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::cell::Cell;
use std::collections::HashMap;
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;

/// The parts file in a chat's folder.
pub const PARTS_FILE: &str = "session.parts.json";

thread_local! {
    /// Set while the store serializes a chat's metadata for its own files: the large fields are
    /// left out (`skip_commands`, `skip_tools`, `tools_without_rows`).
    static SPLITTING: Cell<bool> = const { Cell::new(false) };
}

#[cfg(test)]
thread_local! {
    /// Tests: the metadata bytes this thread's saves wrote (parts files, `session.json` by
    /// `LocalStore::save`, journal `meta` records), for the before and after of a save's cost.
    pub(crate) static WRITTEN: Cell<u64> = const { Cell::new(0) };
    /// Tests: the parts this thread hashed for a fingerprint, in bytes.
    pub(crate) static HASHED: Cell<u64> = const { Cell::new(0) };
}

/// Counts `n` bytes in [`WRITTEN`] (no-op outside tests).
#[inline]
pub(crate) fn note_written(_n: usize) {
    #[cfg(test)]
    WRITTEN.with(|w| w.set(w.get().saturating_add(_n as u64)));
}

fn splitting() -> bool {
    SPLITTING.with(Cell::get)
}

/// Runs `f` with the large fields left out of every `SessionMeta` it serializes on this thread.
fn split<T>(f: impl FnOnce() -> T) -> T {
    struct Reset(bool);
    impl Drop for Reset {
        fn drop(&mut self) {
            SPLITTING.with(|s| s.set(self.0));
        }
    }
    let _reset = Reset(SPLITTING.with(|s| s.replace(true)));
    f()
}

/// `SessionMeta::available_commands`' `skip_serializing_if`.
pub(crate) fn skip_commands(commands: &Option<CompactJson>) -> bool {
    commands.is_none() || splitting()
}

/// `SessionMeta::tools`' `skip_serializing_if`: split, only `mutable` and `off` stay.
pub(crate) fn skip_tools(tools: &ToolInventory) -> bool {
    if splitting() { !tools.mutable && tools.off.is_empty() } else { tools.is_empty() }
}

/// `SessionMeta::tools`' `serialize_with`: split, without its rows.
pub(crate) fn tools_without_rows<S: serde::Serializer>(
    tools: &ToolInventory,
    serializer: S,
) -> std::result::Result<S::Ok, S::Error> {
    if splitting() {
        #[derive(Serialize)]
        struct Small<'a> {
            mutable: bool,
            #[serde(skip_serializing_if = "none_of")]
            off: &'a [String],
        }
        Small { mutable: tools.mutable, off: &tools.off }.serialize(serializer)
    } else {
        tools.serialize(serializer)
    }
}

/// The parts as the parts file holds them.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PartsOut<'a> {
    fingerprint: &'a str,
    #[serde(skip_serializing_if = "no_value")]
    available_commands: &'a Option<CompactJson>,
    #[serde(skip_serializing_if = "none_of")]
    tool_rows: &'a [ToolRow],
}

fn no_value(value: &&Option<CompactJson>) -> bool {
    value.is_none()
}

fn none_of<T>(items: &&[T]) -> bool {
    items.is_empty()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartsIn {
    #[serde(default)]
    fingerprint: String,
    #[serde(default, deserialize_with = "CompactJson::deserialize_opt_interned")]
    available_commands: Option<CompactJson>,
    #[serde(default)]
    tool_rows: SharedRows,
}

/// The fields hashed, in one order.
#[derive(Serialize)]
struct Hashed<'a> {
    commands: &'a Option<CompactJson>,
    rows: &'a [ToolRow],
}

/// FNV-1a 64 over the bytes written, with their count: stable across builds, so a parts file
/// another run wrote is recognized.
struct Fnv(u64, u64);

impl Write for Fnv {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        for &b in bytes {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(0x0100_0000_01b3);
        }
        self.1 = self.1.wrapping_add(bytes.len() as u64);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// The parts' fingerprint: hashed as they serialize, nothing allocated, nothing written.
pub(super) fn fingerprint(meta: &SessionMeta) -> String {
    let mut hash = Fnv(0xcbf2_9ce4_8422_2325, 0);
    let hashed = Hashed { commands: &meta.available_commands, rows: &meta.tools.rows };
    // A writer that never fails: an error here is a value that does not serialize, which the
    // metadata's own write reports.
    let _ = serde_json::to_writer(&mut hash, &hashed);
    #[cfg(test)]
    HASHED.with(|h| h.set(h.get().saturating_add(hash.1)));
    format!("{:016x}{:x}", hash.0, hash.1)
}

fn has_parts(meta: &SessionMeta) -> bool {
    meta.available_commands.is_some() || !meta.tools.rows.is_empty()
}

/// A file's identity and size: a write by rename gives it a new id.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    ino: u64,
    len: u64,
    modified_ns: u128,
}

fn read_fingerprint_on_disk(dir: &Path) -> Option<String> {
    #[derive(Deserialize)]
    struct FingerprintOnly {
        #[serde(default)]
        fingerprint: String,
    }
    let mut file = crate::config::private_state_file(&dir.join(PARTS_FILE)).ok()?;
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut file, &mut bytes).ok()?;
    let parts: FingerprintOnly = serde_json::from_slice(&bytes).ok()?;
    Some(parts.fingerprint)
}

fn stamp(path: &Path) -> Option<Stamp> {
    Some(stamp_metadata(&crate::home_fs::symlink_metadata(path).ok()?))
}

fn stamp_metadata(meta: &std::fs::Metadata) -> Stamp {
    #[cfg(unix)]
    let ino = std::os::unix::fs::MetadataExt::ino(meta);
    #[cfg(not(unix))]
    let ino = 0;
    let modified_ns = meta
        .modified()
        .ok()
        .and_then(|at| at.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos());
    Stamp { ino, len: meta.len(), modified_ns }
}

/// Most chats kept in [`PartsMemo`]: fits `sessions-2000-attached` with headroom while bounding
/// retained entries and strong `Arc` handles across infinite chats.
pub(crate) const MAX_SEEN: usize = 4096;

/// What the store last wrote or read of each chat's parts file: its fingerprint and the file's
/// stamp then. A save whose parts have that fingerprint, with that same file there, writes none.
pub struct PartsMemo {
    state: Mutex<MemoState>,
}

impl Default for PartsMemo {
    fn default() -> Self {
        Self::with_cap(MAX_SEEN)
    }
}

struct MemoState {
    seen: HashMap<String, Seen>,
    clock: u64,
    cap: usize,
}

impl MemoState {
    fn tick(&mut self) -> u64 {
        self.clock = self.clock.wrapping_add(1);
        self.clock
    }

    fn evict_if_full(&mut self, incoming: &str) {
        if self.cap == 0 || self.seen.contains_key(incoming) || self.seen.len() < self.cap {
            return;
        }
        let drop_count = (self.cap / 16).max(1).min(self.seen.len());
        let mut stamps: Vec<u64> = self.seen.values().map(|s| s.used).collect();
        let pivot = drop_count.saturating_sub(1);
        let (_, cutoff, _) = stamps.select_nth_unstable(pivot);
        let cutoff = *cutoff;
        self.seen.retain(|_, s| s.used > cutoff);
        while self.seen.len() >= self.cap {
            let Some(oldest) = self.seen.keys().next().cloned() else { break };
            self.seen.remove(&oldest);
        }
    }
}

#[derive(Clone)]
struct Seen {
    fingerprint: String,
    stamp: Option<Stamp>,
    /// The parts `fingerprint` was computed from, when this run computed it: the chat's own
    /// shared copies, held so an edit of either detaches it (`Arc::make_mut` of a shared copy)
    /// and is a different copy, never the same one changed in place. A save whose parts are these
    /// copies has this fingerprint without hashing them again: before, every save of a chat
    /// serialized its commands and tool rows (up to ~1 MB) only to hash them, the same bytes each
    /// turn (sessions-2000-attached, `write_snapshot`).
    from: Option<(Option<CompactJson>, SharedRows)>,
    used: u64,
}

impl Seen {
    fn made_from(&self, meta: &SessionMeta) -> bool {
        self.from.as_ref().is_some_and(|(commands, rows)| {
            rows.shares(&meta.tools.rows)
                && match (commands, &meta.available_commands) {
                    (Some(had), Some(has)) => had.shares(has),
                    (None, None) => true,
                    _ => false,
                }
        })
    }
}

impl PartsMemo {
    pub(crate) fn with_cap(cap: usize) -> Self {
        Self { state: Mutex::new(MemoState { seen: HashMap::new(), clock: 0, cap }) }
    }

    fn get(&self, id: &str) -> Option<Seen> {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let used = state.tick();
        let entry = state.seen.get_mut(id)?;
        entry.used = used;
        Some(entry.clone())
    }

    fn set(&self, id: &str, mut seen: Seen) {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.cap == 0 {
            return;
        }
        state.evict_if_full(id);
        seen.used = state.tick();
        state.seen.insert(id.to_owned(), seen);
    }

    /// Forgets `id` (a deleted or evicted chat, or a store that wrote nothing it can vouch for).
    pub fn forget(&self, id: &str) {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner).seen.remove(id);
    }

    /// Drops the strong `Arc` handles pinned for `id` while keeping its fingerprint and stamp
    /// (for a chat evicted while its journal checkpoint is still pending).
    pub fn release_handles(&self, id: &str) {
        if let Some(seen) =
            self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner).seen.get_mut(id)
        {
            seen.from = None;
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner).seen.len()
    }

    #[cfg(test)]
    pub(crate) fn has_handles(&self, id: &str) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .seen
            .get(id)
            .is_some_and(|s| s.from.is_some())
    }

    /// `meta`'s parts' fingerprint: hashed only when its parts are not the copies the memo last
    /// hashed for this chat.
    pub fn fingerprint(&self, meta: &SessionMeta) -> String {
        match self.get(&meta.id) {
            Some(seen) if seen.made_from(meta) => seen.fingerprint,
            _ => fingerprint(meta),
        }
    }

    /// Writes `dir`'s parts file for `meta` unless it holds these parts already; the fingerprint
    /// for the split `session.json`. One `lstat` when nothing changed, and no hash of the parts
    /// when they are the copies the last save had.
    pub fn write(&self, dir: &Path, meta: &SessionMeta) -> Result<String> {
        self.write_inner(dir, meta, true)
    }

    fn write_inner(&self, dir: &Path, meta: &SessionMeta, keep_from: bool) -> Result<String> {
        let known = self.get(&meta.id);
        let fingerprint = match &known {
            Some(seen) if seen.made_from(meta) => seen.fingerprint.clone(),
            _ => fingerprint(meta),
        };
        let from = keep_from.then(|| (meta.available_commands.clone(), meta.tools.rows.clone()));
        let path = dir.join(PARTS_FILE);
        let now = stamp(&path);
        if let Some(seen) = known
            && seen.fingerprint == fingerprint
            && seen.stamp == now
        {
            if keep_from && seen.from.is_none() {
                self.set(
                    &meta.id,
                    Seen { fingerprint: fingerprint.clone(), stamp: now, from, used: 0 },
                );
            }
            return Ok(fingerprint);
        }
        if !has_parts(meta) && now.is_none() {
            self.set(
                &meta.id,
                Seen { fingerprint: fingerprint.clone(), stamp: None, from, used: 0 },
            );
            return Ok(fingerprint);
        }
        let out = PartsOut {
            fingerprint: &fingerprint,
            available_commands: &meta.available_commands,
            tool_rows: &meta.tools.rows,
        };
        let bytes = serde_json::to_vec(&out)?;
        crate::config::write_atomic(&path, &bytes)?;
        note_written(bytes.len());
        self.set(
            &meta.id,
            Seen { fingerprint: fingerprint.clone(), stamp: stamp(&path), from, used: 0 },
        );
        Ok(fingerprint)
    }

    /// For a `session.json` written from an image no save of this run split (one replayed from
    /// an older build's journal holds its parts inline): writes the parts file unless this run
    /// wrote or read this chat's already, which a newer save then owns. The mark's fingerprint.
    pub fn ensure(&self, dir: &Path, meta: &SessionMeta) -> Result<String> {
        match self.get(&meta.id) {
            Some(seen) => Ok(seen.fingerprint),
            None => self.write_inner(dir, meta, false),
        }
    }

    /// Like [`Self::ensure`], for a split save whose initial parts write failed or raced:
    /// preserves any valid `session.parts.json` already on disk after a cache miss rather than
    /// letting an older checkpoint snapshot overwrite a newer save's parts.
    pub fn ensure_if_missing(&self, dir: &Path, meta: &SessionMeta) -> Result<String> {
        if let Some(seen) = self.get(&meta.id) {
            return Ok(seen.fingerprint);
        }
        if let Some(fp) = read_fingerprint_on_disk(dir) {
            return Ok(fp);
        }
        self.write_inner(dir, meta, false)
    }

    /// `meta` as read from `text` (a `session.json` or journal image) in `dir`: a split one gets
    /// its parts from the parts file, and the memo learns them. Returns the merged parts
    /// fingerprint when `text` was split and merged cleanly, or `None` when `text` held inline
    /// parts (or its parts file was missing/unreadable).
    pub fn merge(&self, dir: &Path, text: &[u8], meta: &mut SessionMeta) -> Option<String> {
        self.merge_with(dir, text, meta, || {
            crate::config::private_state_file(&dir.join(PARTS_FILE))
        })
    }

    pub(super) fn merge_held(
        &self,
        dir: &crate::home_fs::PrivateDir,
        text: &[u8],
        meta: &mut SessionMeta,
    ) {
        let _ = self.merge_with(dir.path(), text, meta, || {
            dir.private_file(std::ffi::OsStr::new(PARTS_FILE))
        });
    }

    fn merge_with(
        &self,
        dir: &Path,
        text: &[u8],
        meta: &mut SessionMeta,
        open: impl FnOnce() -> Result<std::fs::File>,
    ) -> Option<String> {
        #[derive(Deserialize)]
        struct Mark {
            #[serde(default, rename = "metaParts")]
            parts: Option<String>,
        }
        let Ok(Mark { parts: Some(_) }) = serde_json::from_slice::<Mark>(text) else {
            // Written whole (an older build, an import): its next save writes the parts file.
            self.forget(&meta.id);
            return None;
        };
        let path = dir.join(PARTS_FILE);
        // The stamp and bytes belong to the same open file, even if its name is replaced.
        let read = || -> Option<(Vec<u8>, Option<Stamp>)> {
            let mut file = open().ok()?;
            let at = Some(stamp_metadata(&file.metadata().ok()?));
            let mut bytes = Vec::new();
            std::io::Read::read_to_end(&mut file, &mut bytes).ok()?;
            Some((bytes, at))
        };
        let Some((bytes, at)) = read() else {
            self.forget(&meta.id);
            return None;
        };
        let Ok(parts) = serde_json::from_slice::<PartsIn>(&bytes) else {
            tracing::warn!(session = %meta.id, "{} does not read", path.display());
            self.forget(&meta.id);
            return None;
        };
        let fp = parts.fingerprint.clone();
        meta.available_commands = parts.available_commands;
        meta.tools.rows = parts.tool_rows;
        // The file's own fingerprint; the next save hashes what it read once.
        self.set(&meta.id, Seen { fingerprint: parts.fingerprint, stamp: at, from: None, used: 0 });
        Some(fp)
    }
}

/// `meta` as compact JSON for the store's own files: without its parts, with their fingerprint.
pub fn to_vec(meta: &SessionMeta, fingerprint: &str) -> serde_json::Result<Vec<u8>> {
    split(|| serde_json::to_vec(&Marked { meta, mark: fingerprint }))
}

/// `meta` as compact JSON without its parts, into `writer`: what a save writes, less the parts the
/// caller compares by their shared copies (the metadata writer's digest, `hub/meta_save.rs`).
pub(crate) fn to_writer_without_parts(
    writer: impl std::io::Write,
    meta: &SessionMeta,
) -> serde_json::Result<()> {
    split(|| serde_json::to_writer(writer, meta))
}

/// `to_vec`, pretty (`session.json`).
pub fn to_string_pretty(meta: &SessionMeta, fingerprint: &str) -> serde_json::Result<String> {
    split(|| serde_json::to_string_pretty(&Marked { meta, mark: fingerprint }))
}

/// A split `session.json` (or journal image): the metadata, and the parts' fingerprint under
/// `metaParts`.
#[derive(Serialize)]
struct Marked<'a> {
    #[serde(flatten)]
    meta: &'a SessionMeta,
    #[serde(rename = "metaParts")]
    mark: &'a str,
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "meta_parts_tests.rs"]
mod tests;
