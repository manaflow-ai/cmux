//! The on-disk form of a peer session's copy (`peer_snapshot.rs`): one file per session,
//! `peer-snapshots/<hex peer>/<hex muxSessionId>.json` in the daemon's home, beside `peers/` and
//! never in it: what lists the peer caches (`peers/<peer>.json`, `peer_cache.rs`) never sees it.
//! Its first line is the copy's `Head` (whose session it is, its generation, lastSeq, capturedAt,
//! the last-known row), then a record a line, oldest first. Names are
//! lowercase hex, so two ids that differ only in case never share a file on a case-insensitive
//! volume. A file is always written whole to a temporary file renamed over the old one
//! (`config::write_atomic`): a full disk or a crash leaves the old copy or the new one, never a
//! mix, and no file of another copy can join it. One that does not read whole (a cut line,
//! another session's head) is not a copy. Nothing here follows a symlink.

use anyhow::{Context as _, Result};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::{BufRead as _, Read as _, Write};
use std::path::{Path, PathBuf};

pub(super) type Key = (String, String);
pub(super) type Writer = fn(&Path, &[u8]) -> Result<()>;

/// An id longer than this is not kept: its hex name must fit a file name (255 bytes) with the
/// temporary suffix `config::write_atomic` gives it, `.tmp-<u32 pid>` (15 bytes).
const ID_BYTES: usize = 100;
/// The longest temporary suffix `config::write_atomic` puts in place of `.json`.
#[cfg(test)]
const TMP_SUFFIX_BYTES: usize = ".tmp-".len() + 10;
const EXT: &str = "json";

#[derive(Default, Clone, PartialEq, Debug, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Head {
    pub peer: String,
    pub session_id: String,
    pub generation: Option<u64>,
    /// The seqs the copy covers, `first_seq..=last_seq`: every record of them the pages asked
    /// for, so a page or record joins it only next to or inside them.
    pub first_seq: u64,
    pub last_seq: u64,
    /// The highest seq the peer was seen at for this copy (its pages' `lastSeq`, its records).
    pub host_last_seq: u64,
    /// The seq from which the copy saw every record: a copy started past a gap starts it
    /// again; a bound that cuts the oldest records does not (`open_delivery.rs` `whole`).
    #[serde(skip_serializing_if = "is_zero")]
    pub since: u64,
    pub captured_at: u64,
    pub from_start: bool,
    pub summary: Value,
    /// The prompt before the retained run. Optional so older files still open unchanged.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_opener: Option<Value>,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

pub(super) fn record_bytes(v: &Value) -> u64 {
    struct Counter(u64);
    impl Write for Counter {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(buf.len() as u64);
            Ok(buf.len())
        }

        fn write_all(&mut self, buf: &[u8]) -> std::io::Result<()> {
            self.0 = self.0.saturating_add(buf.len() as u64);
            Ok(())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mut counter = Counter(0);
    serde_json::to_writer(&mut counter, v).map_or(0, |_| counter.0.saturating_add(1))
}

/// A record's seq: from 1, and below 2^53 (what a client's number holds exactly), so no bound's
/// `seq + 1` can overflow.
pub(super) fn seq_of(v: &Value) -> Option<u64> {
    v.get("seq").and_then(Value::as_u64).filter(|s| (1..1 << 53).contains(s))
}

fn hex(s: &str) -> Option<String> {
    use std::fmt::Write as _;
    (!s.is_empty() && s.len() <= ID_BYTES).then(|| {
        s.bytes().fold(String::with_capacity(s.len() * 2), |mut out, b| {
            let _ = write!(out, "{b:02x}");
            out
        })
    })
}

fn unhex(s: &str) -> Option<String> {
    let lower = |c: u8| c.is_ascii_digit() || (b'a'..=b'f').contains(&c);
    if s.is_empty() || !s.len().is_multiple_of(2) || !s.bytes().all(lower) {
        return None;
    }
    let bytes: Option<Vec<u8>> = (0..s.len())
        .step_by(2)
        .map(|i| s.get(i..i + 2).and_then(|h| u8::from_str_radix(h, 16).ok()))
        .collect();
    String::from_utf8(bytes?).ok().filter(|id| id.len() <= ID_BYTES)
}

/// Where every copy lives in the daemon's home `home`.
pub(super) fn root(home: &Path) -> PathBuf {
    home.join("peer-snapshots")
}

pub(super) fn peer_dir(root: &Path, peer: &str) -> Option<PathBuf> {
    Some(root.join(hex(peer)?))
}

/// The file of session `key`; None for an id that cannot be kept.
pub(super) fn path(root: &Path, key: &Key) -> Option<PathBuf> {
    Some(peer_dir(root, &key.0)?.join(format!("{}.{EXT}", hex(&key.1)?)))
}

/// Whether a head line of `len` bytes, with its newline, is within [`super::HEAD_BYTES`]: the one
/// bound the writer and both readers hold it to.
pub(super) fn head_fits(len: u64) -> bool {
    len < super::HEAD_BYTES
}

/// A record as a copy holds it: its compact JSON text, never a tree. A tree is a map per object
/// (640 bytes a leaf) and a string per key: about 8 times the text on the owner's Mac, where the
/// 64 MiB of records [`super::MEMORY_BYTES`] counts (their text) held about 500 MB as trees, the
/// largest holder of the daemon's heap (2026-12-02). The text is also the file's line, so a write
/// serializes nothing and keeps no second copy of it. A reader that needs the record's fields
/// parses it then ([`Rec::value`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Rec(Box<str>);

impl Rec {
    /// `v`, as compact text: what a file's line holds, and what [`record_bytes`] counts.
    pub(super) fn new(v: &Value) -> Self {
        Self(serde_json::to_string(v).unwrap_or_default().into_boxed_str())
    }

    /// The record's text.
    pub(super) fn text(&self) -> &str {
        &self.0
    }

    /// Bytes it takes in a file: its text and its newline (`record_bytes` of its value).
    pub(super) fn bytes(&self) -> u64 {
        (self.0.len() as u64).saturating_add(1)
    }

    /// The record as a tree, parsed now.
    pub(super) fn value(&self) -> Value {
        serde_json::from_str(&self.0).unwrap_or(Value::Null)
    }

    /// Whether it opens a turn ([`super::starts_turn`]); only a record whose text names a user
    /// message is parsed.
    pub(super) fn starts_turn(&self) -> bool {
        self.0.contains("\"user_message\"") && super::starts_turn(&self.value())
    }
}

/// A copy as written: its head line, then its records.
pub(super) fn encode(head: &Head, records: &BTreeMap<u64, Rec>) -> Vec<u8> {
    let mut out = serde_json::to_vec(head).unwrap_or_default();
    out.push(b'\n');
    for r in records.values() {
        // An empty one did not serialize: left out.
        if !r.text().is_empty() {
            out.extend_from_slice(r.text().as_bytes());
            out.push(b'\n');
        }
    }
    out
}

/// What a copy's file `bytes` (its `encode` of `head`) holds apart from `capturedAt`: a write
/// whose content matches the one on disk but for when it was captured touches nothing
/// (`Store::write_one`). A capture time alone never rewrites a file: the live copy keeps it in
/// memory (what readers are answered from), and on disk it stays the time the content last
/// changed, which is all a restart uses it for (its least-recently-used order).
pub(super) fn content_hash(head: &Head, bytes: &[u8]) -> u64 {
    use std::hash::{Hash as _, Hasher as _};
    let records = bytes.iter().position(|b| *b == b'\n').map_or(&[][..], |h| &bytes[h..]);
    let head = Head { captured_at: 0, ..head.clone() };
    let mut hasher = std::hash::DefaultHasher::new();
    serde_json::to_vec(&head).unwrap_or_default().hash(&mut hasher);
    records.hash(&mut hasher);
    hasher.finish()
}

fn open(path: &Path) -> Result<Option<std::fs::File>> {
    match crate::config::private_state_file(path) {
        Ok(file) => Ok(Some(file)),
        Err(e)
            if e.downcast_ref::<std::io::Error>().map(std::io::Error::kind)
                == Some(std::io::ErrorKind::NotFound) =>
        {
            Ok(None)
        }
        Err(e) => Err(e),
    }
}

fn head_of(line: &str, key: &Key) -> Result<Head> {
    let mut head: Head = serde_json::from_str(line).context("the head line does not parse")?;
    anyhow::ensure!(head.peer == key.0 && head.session_id == key.1, "another session's copy");
    // A row an older run kept whole costs a copy here what it does not use.
    super::trim_row(&mut head.summary);
    head.turn_opener = head.turn_opener.filter(|r| {
        super::starts_turn(r)
            && super::of_session(r, key)
            && seq_of(r).is_some_and(|s| s < head.first_seq)
    });
    Ok(head)
}

/// The head of session `key`'s copy, reading only its first line; None when there is none.
pub(super) fn read_head(path: &Path, key: &Key) -> Result<Option<Head>> {
    let Some(file) = open(path)? else { return Ok(None) };
    anyhow::ensure!(file.metadata()?.len() <= super::FILE_BYTES, "the copy is past its bound");
    let mut line = String::new();
    // The line and its newline within the bound, as `head_fits` holds a write to.
    std::io::BufReader::new(file.take(super::HEAD_BYTES)).read_line(&mut line)?;
    anyhow::ensure!(line.ends_with('\n'), "the head line is cut or past its bound");
    head_of(line.trim_end(), key).map(Some)
}

/// Session `key`'s whole copy; an error when any line does not read (never half a copy).
pub(super) fn read(path: &Path, key: &Key) -> Result<Option<(Head, BTreeMap<u64, Rec>)>> {
    let Some(file) = open(path)? else { return Ok(None) };
    let mut text = String::new();
    file.take(super::FILE_BYTES + 1).read_to_string(&mut text)?;
    anyhow::ensure!(text.len() as u64 <= super::FILE_BYTES, "the copy is past its bound");
    anyhow::ensure!(text.ends_with('\n'), "the copy is cut");
    let mut lines = text.lines();
    let first = lines.next().unwrap_or_default();
    anyhow::ensure!(head_fits(first.len() as u64), "the head line is past its bound");
    let head = head_of(first, key)?;
    let mut records = BTreeMap::new();
    for line in lines {
        let v: Value = serde_json::from_str(line).context("a record line does not parse")?;
        let seq = seq_of(&v).context("a record without a seq")?;
        anyhow::ensure!(super::of_session(&v, key), "another session's record");
        records.insert(seq, Rec::new(&v));
    }
    Ok(Some((head, records)))
}

/// Writes session `key`'s copy whole, through a temporary file renamed in.
pub(super) fn write(write: Writer, root: &Path, key: &Key, bytes: &[u8]) -> Result<u64> {
    // Never a file the readers refuse: past its bound, or a head line past its own.
    // Whole lines only (`encode`), as the readers take them.
    let head = bytes.iter().position(|b| *b == b'\n');
    anyhow::ensure!(bytes.ends_with(b"\n"), "the copy ends in a cut line");
    anyhow::ensure!(bytes.len() as u64 <= super::FILE_BYTES, "the copy is past its bound");
    anyhow::ensure!(head.is_some_and(|h| head_fits(h as u64)), "its head is past its bound");
    let dir = peer_dir(root, &key.0).context("a peer name that cannot be kept")?;
    let path = path(root, key).context("a session id that cannot be kept")?;
    crate::config::private_state_dir(root)?;
    crate::config::private_state_dir(&dir)?;
    write(&path, bytes)?;
    Ok(bytes.len() as u64)
}

/// What a scan found: each copy (its key, file and size) and every other entry, to remove.
#[derive(Default, Debug)]
pub(super) struct Found {
    pub copies: Vec<(Key, PathBuf, u64)>,
    pub stray: Vec<(PathBuf, u64)>,
    /// Peer directories with nothing in them, removed only while they stay empty.
    pub empty: Vec<PathBuf>,
}

/// Every copy under `root`. An error when a directory cannot be read, or `root` is not a private
/// directory of this user (a symlink, another owner's): then what is on disk is not known, and
/// nothing is written or removed until it is.
pub(super) fn scan(root: &Path) -> Result<Found> {
    let mut found = Found::default();
    crate::config::private_state_dir(root)?;
    let entries = std::fs::read_dir(root).with_context(|| format!("read {}", root.display()))?;
    for entry in entries {
        let entry = entry?;
        // `symlink_metadata`: a symlink is itself (stray, removed as a link), never what it names.
        let (path, meta) = (entry.path(), std::fs::symlink_metadata(entry.path())?);
        let peer = entry.file_name().to_str().and_then(unhex);
        let Some(peer) = peer.filter(|_| meta.is_dir()) else {
            found.stray.push((path, meta.len()));
            continue;
        };
        let mut held = false;
        for inner in std::fs::read_dir(&path).with_context(|| format!("read {}", path.display()))? {
            let inner = inner?;
            let (file, meta) = (inner.path(), std::fs::symlink_metadata(inner.path())?);
            let name = inner.file_name();
            let mux = name.to_str().and_then(|n| n.strip_suffix(".json")).and_then(unhex);
            // A file past the bound is not a copy whatever it holds.
            match mux.filter(|_| meta.is_file() && meta.len() <= super::FILE_BYTES) {
                Some(mux) => found.copies.push(((peer.clone(), mux), file, meta.len())),
                None => found.stray.push((file, meta.len())),
            }
            held = true;
        }
        if !held {
            found.empty.push(path);
        }
    }
    Ok(found)
}

/// Removes `path` (a file, a symlink itself, or a directory), never following a symlink.
pub(super) fn remove(path: &Path) -> std::io::Result<()> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    let gone = if meta.is_dir() {
        crate::home_fs::remove_dir_all(path)
    } else {
        crate::home_fs::remove_file(path)
    };
    match gone {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        other => other,
    }
}

#[cfg(test)]
#[path = "disk_tests.rs"]
pub(super) mod tests;
