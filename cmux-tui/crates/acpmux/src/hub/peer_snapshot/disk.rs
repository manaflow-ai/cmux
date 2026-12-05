//! The on-disk form of a peer session's copy (`peer_snapshot.rs`): one file per session,
//! `peer-snapshots/<hex peer>/<hex muxSessionId>.json` in the daemon's home, beside `peers/` and
//! never in it: what lists the peer caches (`peers/<peer>.json`, `peer_cache.rs`) never sees it.
//! Its first line is the copy's `Head` (whose session it is, its generation, lastSeq, capturedAt,
//! the last-known row), then a record a line, oldest first. Names are
//! lowercase hex, so two ids that differ only in case never share a file on a case-insensitive
//! volume. A file is written whole to a temporary file renamed over the old one
//! (`config::write_atomic`): a full disk or a crash leaves the old copy or the new one, never a
//! mix, and no file of another copy can join it. One that does not read whole (a cut line,
//! another session's head) is not a copy. Nothing here follows a symlink.
//!
//! A copy that only gained records since this run wrote its file is appended to instead
//! ([`append`]): one line of the new records (`{"peerSnapshotRecords":[...]}`), then the copy's
//! head whole as one line (`{"peerSnapshotHead":{...}}`), which commits them. The reader takes
//! the last head, records only up to the last head line (a records line no head follows is an
//! append a crash cut short, as is a cut last line of an append), and none before the head's
//! `firstSeq` (records a bound cut since the file was written whole). Before, every write was
//! whole: a live chat's 130 KB copy was written again, a temporary file and a rename, for each
//! few records it gained, and the copies were the daemon's largest steady writer (the owner's
//! Mac, 2026-11-30: 80 files and 12.5 MB in 30 s). An append's file stays within twice its
//! content and [`super::FILE_BYTES`]; past either the next write is whole again.

use anyhow::{Context as _, Result};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::{BufRead as _, Read as _, Write};
use std::path::{Path, PathBuf};

pub(super) type Key = (String, String);
pub(super) type Writer = fn(&Path, &[u8]) -> Result<()>;
/// Appends bytes to the file at a path, which must be a file of the given length (none other
/// than the one this run wrote).
pub(super) type Appender = fn(&Path, u64, &[u8]) -> Result<()>;

/// The prefix of an appended records line, and of an appended head line.
const RECORDS_LINE: &[u8] = b"{\"peerSnapshotRecords\":";
const HEAD_LINE: &[u8] = b"{\"peerSnapshotHead\":";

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

/// Each record's line (with its newline) as a copy's last write encoded it, by seq. A record
/// that did not serialize has an empty line: left out, as before, and not tried again.
pub(super) type Lines = BTreeMap<u64, Box<[u8]>>;

/// A copy as written: its head line, then its records.
#[cfg(test)]
pub(super) fn encode(head: &Head, records: &BTreeMap<u64, Value>) -> Vec<u8> {
    encode_with(head, records, &mut Lines::new())
}

/// [`encode`], serializing only the records `lines` does not hold yet. A copy is written whole
/// every [`super::FLUSH_AFTER`] while its session runs, and up to [`super::SESSION_EVENTS`]
/// records long: serializing every record again on each write was 16% of the hub's CPU with
/// 2,000 sessions (cmux-ci job af351a0fd73574da6179a98b). `lines` comes back holding exactly
/// the seqs of `records`; the caller drops a seq's line whenever its record changes.
pub(super) fn encode_with(
    head: &Head,
    records: &BTreeMap<u64, Value>,
    lines: &mut Lines,
) -> Vec<u8> {
    let mut out = Vec::new();
    let _ = encode_into(head, records, lines, &mut out);
    out
}

/// What [`encode_into`] changed of a copy's lines since its last encoding: the lowest seq it
/// serialized (a record that came or changed) and the highest it dropped (one gone from the
/// records). A copy whose lowest new seq is past every seq its file holds, and that dropped only
/// seqs before its `firstSeq`, may be appended to ([`encode_append`]) instead of written whole.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(super) struct Changed {
    pub new_from: Option<u64>,
    pub dropped_to: Option<u64>,
}

/// [`encode_with`] into `out`, cleared first: the store keeps one buffer for every write, so a
/// write does not grow a new one to the copy's size each time.
pub(super) fn encode_into(
    head: &Head,
    records: &BTreeMap<u64, Value>,
    lines: &mut Lines,
    out: &mut Vec<u8>,
) -> Changed {
    let mut changed = Changed::default();
    out.clear();
    if serde_json::to_writer(&mut *out, head).is_err() {
        out.clear();
    }
    out.push(b'\n');
    let mut old = std::mem::take(lines);
    for (seq, r) in records {
        let line = old.remove(seq).unwrap_or_else(|| {
            changed.new_from = Some(changed.new_from.map_or(*seq, |s| s.min(*seq)));
            let mut line = Vec::new();
            // One that does not serialize is left out, as it was before.
            if serde_json::to_writer(&mut line, r).is_ok() {
                line.push(b'\n');
            } else {
                line.clear();
            }
            line.into_boxed_slice()
        });
        out.extend_from_slice(&line);
        lines.insert(*seq, line);
    }
    changed.dropped_to = old.keys().next_back().copied();
    changed
}

/// What an append to a copy's file adds (module docs): the lines of the records after seq
/// `after` in `lines` (as [`encode_into`] left them), as one line, and then `head_line` (the head
/// line of the copy's whole encoding, its newline included) as the line that commits them.
pub(super) fn encode_append(head_line: &[u8], lines: &Lines, after: u64, out: &mut Vec<u8>) {
    out.clear();
    let mut new = lines
        .range(after.saturating_add(1)..)
        .map(|(_, line)| line.strip_suffix(b"\n").unwrap_or(line))
        .filter(|line| !line.is_empty())
        .peekable();
    if new.peek().is_some() {
        out.extend_from_slice(RECORDS_LINE);
        out.push(b'[');
        for (i, line) in new.enumerate() {
            if i > 0 {
                out.push(b',');
            }
            out.extend_from_slice(line);
        }
        out.extend_from_slice(b"]}\n");
    }
    out.extend_from_slice(HEAD_LINE);
    out.extend_from_slice(head_line.strip_suffix(b"\n").unwrap_or(head_line));
    out.extend_from_slice(b"}\n");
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
    let head: Head = serde_json::from_str(line).context("the head line does not parse")?;
    checked_head(head, key)
}

/// An appended head line's head (`{"peerSnapshotHead":{...}}`); None for any other line.
fn appended_head(line: &str, key: &Key) -> Option<Result<Head>> {
    #[derive(serde::Deserialize)]
    struct Line {
        #[serde(rename = "peerSnapshotHead")]
        head: Head,
    }
    line.as_bytes().starts_with(HEAD_LINE).then(|| {
        let line: Line = serde_json::from_str(line).context("an appended head does not parse")?;
        checked_head(line.head, key)
    })
}

fn checked_head(mut head: Head, key: &Key) -> Result<Head> {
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

/// The head of session `key`'s copy, reading only its first line, and its last when an append
/// put a head there; None when there is none.
pub(super) fn read_head(path: &Path, key: &Key) -> Result<Option<Head>> {
    use std::io::{Seek as _, SeekFrom};
    let Some(file) = open(path)? else { return Ok(None) };
    let len = file.metadata()?.len();
    anyhow::ensure!(len <= super::FILE_BYTES, "the copy is past its bound");
    let mut line = String::new();
    // The line and its newline within the bound, as `head_fits` holds a write to.
    let mut reader = std::io::BufReader::new(file);
    (&mut reader).take(super::HEAD_BYTES).read_line(&mut line)?;
    anyhow::ensure!(line.ends_with('\n'), "the head line is cut or past its bound");
    let first = head_of(line.trim_end(), key)?;
    if len <= line.len() as u64 {
        return Ok(Some(first));
    }
    // The last line: an appended head (within its bound, a few KB) when an append was the last
    // write. A small read first, the head's whole bound only when the line is longer.
    let mut file = reader.into_inner();
    for window in [16 << 10, super::HEAD_BYTES + HEAD_LINE.len() as u64 + 2] {
        let from = len.saturating_sub(window).max(line.len() as u64);
        file.seek(SeekFrom::Start(from))?;
        let mut tail = Vec::new();
        (&mut file).take(len - from).read_to_end(&mut tail)?;
        if !tail.ends_with(b"\n") {
            // An append a crash cut short: the whole read knows which head commits.
            return read(path, key).map(|copy| copy.map(|(head, _)| head));
        }
        let body = &tail[..tail.len() - 1];
        let start = match body.iter().rposition(|b| *b == b'\n') {
            Some(at) => at + 1,
            // The window holds no line start: the last line starts before it, unless the window
            // reaches back to the first line's end.
            None if from == line.len() as u64 => 0,
            None => continue,
        };
        let last = std::str::from_utf8(&body[start..]).context("the last line is not text")?;
        return match appended_head(last, key) {
            Some(head) => head.map(Some),
            None => Ok(Some(first)),
        };
    }
    // A last line longer than any head line: a record, so no append wrote the last head.
    Ok(Some(first))
}

/// Session `key`'s whole copy; an error when any line does not read (never half a copy).
pub(super) fn read(path: &Path, key: &Key) -> Result<Option<(Head, BTreeMap<u64, Value>)>> {
    let Some(file) = open(path)? else { return Ok(None) };
    let mut text = String::new();
    file.take(super::FILE_BYTES + 1).read_to_string(&mut text)?;
    anyhow::ensure!(text.len() as u64 <= super::FILE_BYTES, "the copy is past its bound");
    if !text.ends_with('\n') {
        // Only an append is ever cut (a whole write is renamed in): what it cut is not the copy.
        let start = text.rfind('\n').map_or(0, |at| at + 1);
        let cut = text.as_bytes()[start..].to_vec();
        anyhow::ensure!(
            start > 0
                && (cut.starts_with(RECORDS_LINE)
                    || cut.starts_with(HEAD_LINE)
                    || HEAD_LINE.starts_with(&cut)
                    || RECORDS_LINE.starts_with(&cut)),
            "the copy is cut"
        );
        text.truncate(start);
    }
    let mut lines = text.lines();
    let first = lines.next().unwrap_or_default();
    anyhow::ensure!(head_fits(first.len() as u64), "the head line is past its bound");
    let mut head = head_of(first, key)?;
    let mut records = BTreeMap::new();
    let record = |v: Value| -> Result<(u64, Value)> {
        let seq = seq_of(&v).context("a record without a seq")?;
        anyhow::ensure!(super::of_session(&v, key), "another session's record");
        Ok((seq, v))
    };
    // Appended records wait for the head that commits them.
    let (mut pending, mut appended) = (Vec::new(), false);
    for line in lines {
        if let Some(next) = appended_head(line, key) {
            head = next?;
            records.extend(pending.drain(..));
            appended = true;
        } else if line.as_bytes().starts_with(RECORDS_LINE) {
            #[derive(serde::Deserialize)]
            struct Line {
                #[serde(rename = "peerSnapshotRecords")]
                records: Vec<Value>,
            }
            let line: Line =
                serde_json::from_str(line).context("an appended records line does not parse")?;
            for v in line.records {
                pending.push(record(v)?);
            }
        } else {
            let v: Value = serde_json::from_str(line).context("a record line does not parse")?;
            let (seq, v) = record(v)?;
            records.insert(seq, v);
        }
    }
    if appended {
        // Records a bound cut after the file was written whole are still in it.
        records.retain(|seq, _| *seq >= head.first_seq);
    }
    Ok(Some((head, records)))
}

/// Appends `bytes` ([`encode_append`]) to session `key`'s copy, whose file must be the
/// `expect` bytes this run last wrote of it; an error leaves it to a whole write.
pub(super) fn append(
    append: Appender,
    root: &Path,
    key: &Key,
    expect: u64,
    bytes: &[u8],
) -> Result<u64> {
    anyhow::ensure!(bytes.ends_with(b"\n"), "the append ends in a cut line");
    let total = expect.saturating_add(bytes.len() as u64);
    anyhow::ensure!(total <= super::FILE_BYTES, "the copy would be past its bound");
    let path = path(root, key).context("a session id that cannot be kept")?;
    append(&path, expect, bytes)?;
    Ok(bytes.len() as u64)
}

/// The store's appender: `bytes` at the end of `path`, a file of this user of exactly `expect`
/// bytes (never a symlink, nor a file some other writer replaced or grew), synced.
pub(super) fn append_synced(path: &Path, expect: u64, bytes: &[u8]) -> Result<()> {
    crate::config::refuse_lost_home(path)?;
    let mut options = crate::home_fs::OpenOptions::new();
    options.append(true);
    #[cfg(unix)]
    options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    let mut file =
        options.open(path).with_context(|| format!("open {} to append", path.display()))?;
    #[cfg(unix)]
    crate::config::validate_private_state_file(&file, path)?;
    let len = file.metadata()?.len();
    anyhow::ensure!(len == expect, "the copy's file is {len} bytes, not the {expect} written");
    file.write_all(bytes).with_context(|| format!("append to {}", path.display()))?;
    file.sync_data().with_context(|| format!("sync {}", path.display()))?;
    Ok(())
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
