//! The store on disk: one append log per store directory, written behind
//! the store by one writer thread, in batches.
//!
//! - **Write-behind.** A change goes into memory at once and shows on the
//!   next frame; its record is queued for the writer. The writer takes every
//!   queued batch at once, keeps the newest record per key, appends them and
//!   syncs: many changes in a burst cost one write.
//! - **Versioned.** Every record carries its key's version. Loading keeps the
//!   newest version of each key, so the disk never serves an older value
//!   than one it already holds, whatever order batches landed in.
//! - **Crash-safe.** A record is `len (u32 LE) | hash (u64 LE, FNV-1a of the
//!   body) | body`. A torn or corrupt tail (a crash mid-append) is cut off at
//!   the last whole record when the log is opened. Compaction writes a new
//!   log beside the old one and renames it over, so a crash leaves one or
//!   the other.
//! - **A failed write is not a hole.** An append that fails (a full disk)
//!   may leave torn bytes that every later record would land behind, and the
//!   reader would cut them all off. So after a failure the writer appends
//!   nothing: its next pass rewrites the whole log from memory (a
//!   compaction), which also writes the batch that failed. A record whose
//!   body the reader would refuse (over [`MAX_BODY`]) is written as a
//!   removal, so the log never serves an older value in its place.
//! - **Bounded.** When the log holds more than twice its live bytes (plus a
//!   floor), the writer compacts it to the live records only. The store's
//!   live set is one record per row, document and Mac.
//! - **One writer.** Only the writer thread touches the files after open.
//!   [`DiskWriter::flush`] waits until everything queued before it is on
//!   disk; dropping the writer flushes and joins it.

use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread::JoinHandle;

const MAGIC: &[u8] = b"cmux-workspaces-list/1\n";
const LOG: &str = "rows.log";
const COMPACT_TMP: &str = "rows.log.tmp";
/// Compact once the log passes twice its live bytes and this floor.
const COMPACT_FLOOR: u64 = 1 << 20;
/// The largest record body the log reads back (a corrupt length past this
/// ends the log).
const MAX_BODY: u32 = 8 << 20;
/// A record's length and hash, before its body.
const RECORD_HEAD: u64 = 12;

/// One record: the newest value of `key` at `version`, or its removal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Record {
    Put { key: String, version: u64, bytes: Vec<u8> },
    Delete { key: String, version: u64 },
}

impl Record {
    pub fn key(&self) -> &str {
        match self {
            Record::Put { key, .. } | Record::Delete { key, .. } => key,
        }
    }

    pub fn version(&self) -> u64 {
        match self {
            Record::Put { version, .. } | Record::Delete { version, .. } => *version,
        }
    }

    fn encode(&self, out: &mut Vec<u8>) {
        out.reserve(usize::try_from(self.size()).unwrap_or(0));
        let head = out.len();
        out.extend_from_slice(&[0u8; 12]);
        match self {
            Record::Put { key, version, bytes } => {
                out.push(1);
                put_bytes(out, key.as_bytes());
                out.extend_from_slice(&version.to_le_bytes());
                put_bytes(out, bytes);
            }
            Record::Delete { key, version } => {
                out.push(2);
                put_bytes(out, key.as_bytes());
                out.extend_from_slice(&version.to_le_bytes());
            }
        }
        let body_start = head + 12;
        let (body_len, hash) = match out.get(body_start..) {
            Some(body) => (u32::try_from(body.len()).unwrap_or(u32::MAX), fnv1a(body)),
            None => (0, fnv1a(&[])),
        };
        if let Some(slot) = out.get_mut(head..body_start) {
            if let Some(len_slot) = slot.get_mut(..4) {
                len_slot.copy_from_slice(&body_len.to_le_bytes());
            }
            if let Some(hash_slot) = slot.get_mut(4..12) {
                hash_slot.copy_from_slice(&hash.to_le_bytes());
            }
        }
    }

    /// Its encoded length: length and hash (12), tag (1), key (4 + n),
    /// version (8), and a put's bytes (4 + n).
    fn size(&self) -> u64 {
        let size = match self {
            Record::Put { key, bytes, .. } => 29 + key.len() + bytes.len(),
            Record::Delete { key, .. } => 25 + key.len(),
        };
        size as u64
    }
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&u32::try_from(bytes.len()).unwrap_or(u32::MAX).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn take_bytes(input: &[u8]) -> Option<(&[u8], &[u8])> {
    let (len, rest) = input.split_at_checked(4)?;
    let len = u32::from_le_bytes(len.try_into().ok()?) as usize;
    rest.split_at_checked(len)
}

fn take_u64(input: &[u8]) -> Option<(u64, &[u8])> {
    let (value, rest) = input.split_at_checked(8)?;
    Some((u64::from_le_bytes(value.try_into().ok()?), rest))
}

/// FNV-1a, 64 bit: catches a torn or flipped record, not an adversary.
fn fnv1a(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

/// What a log holds: the newest record of each key (a delete kept as a
/// tombstone, so an older put read later cannot bring the key back).
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Contents {
    pub records: HashMap<String, Record>,
}

enum RecordRef<'a> {
    Put { key: &'a str, version: u64, bytes: &'a [u8] },
    Delete { key: &'a str, version: u64 },
}

fn decode_ref(body: &[u8]) -> Option<RecordRef<'_>> {
    let (&tag, rest) = body.split_first()?;
    let (key, rest) = take_bytes(rest)?;
    let key = std::str::from_utf8(key).ok()?;
    let (version, rest) = take_u64(rest)?;
    match tag {
        1 => {
            let (bytes, rest) = take_bytes(rest)?;
            rest.is_empty().then_some(RecordRef::Put { key, version, bytes })
        }
        2 => rest.is_empty().then_some(RecordRef::Delete { key, version }),
        _ => None,
    }
}

impl Contents {
    fn apply(&mut self, record: Record) {
        if let Some(held) = self.records.get_mut(record.key()) {
            if held.version() <= record.version() {
                *held = record;
            }
        } else {
            self.records.insert(record.key().to_owned(), record);
        }
    }

    fn apply_ref(&mut self, record: RecordRef<'_>) {
        let (key, version) = match record {
            RecordRef::Put { key, version, .. } | RecordRef::Delete { key, version } => {
                (key, version)
            }
        };
        if let Some(held) = self.records.get_mut(key) {
            if held.version() > version {
                return;
            }
            match (held, record) {
                (
                    Record::Put { version: hv, bytes: hb, .. },
                    RecordRef::Put { version, bytes, .. },
                ) => {
                    *hv = version;
                    hb.clear();
                    hb.extend_from_slice(bytes);
                }
                (held, RecordRef::Put { version, bytes, .. }) => {
                    let owned_key = match held {
                        Record::Put { key, .. } | Record::Delete { key, .. } => std::mem::take(key),
                    };
                    *held = Record::Put { key: owned_key, version, bytes: bytes.to_vec() };
                }
                (held, RecordRef::Delete { version, .. }) => {
                    let owned_key = match held {
                        Record::Put { key, .. } | Record::Delete { key, .. } => std::mem::take(key),
                    };
                    *held = Record::Delete { key: owned_key, version };
                }
            }
            return;
        }
        let owned_key = key.to_owned();
        let owned = match record {
            RecordRef::Put { version, bytes, .. } => {
                Record::Put { key: owned_key.clone(), version, bytes: bytes.to_vec() }
            }
            RecordRef::Delete { version, .. } => Record::Delete { key: owned_key.clone(), version },
        };
        self.records.insert(owned_key, owned);
    }

    /// The live values: key -> (version, bytes).
    pub fn values(&self) -> impl Iterator<Item = (&str, u64, &[u8])> {
        self.records.values().filter_map(|record| match record {
            Record::Put { key, version, bytes } => Some((key.as_str(), *version, bytes.as_slice())),
            Record::Delete { .. } => None,
        })
    }

    pub fn get(&self, key: &str) -> Option<(u64, &[u8])> {
        match self.records.get(key)? {
            Record::Put { version, bytes, .. } => Some((*version, bytes.as_slice())),
            Record::Delete { .. } => None,
        }
    }

    fn live_bytes(&self) -> u64 {
        self.records.values().map(Record::size).sum()
    }
}

fn parse_log_bytes(bytes: &[u8]) -> (Contents, u64) {
    let mut contents = Contents::default();
    let Some(mut rest) = bytes.strip_prefix(MAGIC) else {
        // Another format or a torn header: start over.
        return (contents, 0);
    };
    let mut good = MAGIC.len() as u64;
    while let Some((len, after)) = rest.split_first_chunk::<4>() {
        let len = u32::from_le_bytes(*len);
        if len > MAX_BODY {
            break;
        }
        let Some((hash, after)) = take_u64(after) else { break };
        let Some((body, after)) = after.split_at_checked(len as usize) else { break };
        if fnv1a(body) != hash {
            break;
        }
        let Some(record) = decode_ref(body) else { break };
        contents.apply_ref(record);
        good += 12 + u64::from(len);
        rest = after;
    }
    (contents, good)
}

fn read_file_all(file: &mut File) -> io::Result<Vec<u8>> {
    let hint = file.metadata().ok().and_then(|m| usize::try_from(m.len()).ok()).unwrap_or(0);
    let mut bytes = Vec::with_capacity(hint.min(64 << 20));
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// Reads the log in `dir`: every whole record, and the length of the whole
/// part (a torn tail after it is not counted).
fn read_log(path: &Path) -> io::Result<(Contents, u64)> {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok((Contents::default(), 0)),
        Err(e) => return Err(e),
    };
    let bytes = read_file_all(&mut file)?;
    Ok(parse_log_bytes(&bytes))
}

/// Opens the log in `dir` for appending: its contents, and the file cut to
/// its whole records.
pub fn open(dir: &Path) -> io::Result<(Contents, File, u64)> {
    fs::create_dir_all(dir)?;
    let path = dir.join(LOG);
    // A compaction that a crash cut short left its own temp log: the log
    // it would have replaced is still whole.
    let tmp = dir.join(COMPACT_TMP);
    let _ = fs::remove_file(&tmp);
    let mut file = OpenOptions::new().create(true).read(true).append(true).open(&path)?;
    let bytes = read_file_all(&mut file)?;
    let len = bytes.len() as u64;
    let (contents, good) = parse_log_bytes(&bytes);
    if good == 0 {
        file.set_len(0)?;
        file.write_all(MAGIC)?;
        file.sync_data()?;
        return Ok((contents, file, MAGIC.len() as u64));
    }
    if len != good {
        file.set_len(good)?;
        file.sync_data()?;
    }
    Ok((contents, file, good))
}

enum Message {
    Batch(Vec<Record>),
    Flush(Sender<()>),
    Clear(Sender<()>),
}

/// The writer thread's handle.
pub struct DiskWriter {
    tx: Option<Sender<Message>>,
    thread: Option<JoinHandle<()>>,
}

impl std::fmt::Debug for DiskWriter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DiskWriter")
    }
}

struct Writer {
    dir: PathBuf,
    file: File,
    len: u64,
    /// What the log must hold: every record handed to the writer, written or not.
    contents: Contents,
    /// A write failed: the log may end in torn bytes and lacks what failed.
    /// The next pass rewrites it whole instead of appending.
    rewrite: bool,
}

impl Writer {
    fn write(&mut self, records: Vec<Record>) -> io::Result<()> {
        let mut out = Vec::new();
        if records.len() <= 1 {
            for record in records {
                self.stage_record(record, &mut out);
            }
        } else {
            // The newest record per key: a burst of changes to one row is one record.
            let mut newest: HashMap<String, Record> = HashMap::with_capacity(records.len());
            for record in records {
                if let Some(held) = newest.get_mut(record.key()) {
                    if held.version() <= record.version() {
                        *held = record;
                    }
                } else {
                    newest.insert(record.key().to_owned(), record);
                }
            }
            if !self.rewrite {
                let cap: usize =
                    newest.values().map(|r| usize::try_from(r.size()).unwrap_or(0)).sum();
                out.reserve(cap.min(16 << 20));
            }
            for record in newest.into_values() {
                self.stage_record(record, &mut out);
            }
        }
        if self.rewrite {
            return self.compact();
        }
        if out.is_empty() {
            return Ok(());
        }
        if let Err(error) = self.file.write_all(&out).and_then(|()| self.file.sync_data()) {
            // Cut what landed; whether or not that works, the next pass
            // rewrites the log (with this batch, which `contents` holds).
            let _ = self.file.set_len(self.len);
            self.rewrite = true;
            return Err(error);
        }
        self.len += out.len() as u64;
        if self.len > COMPACT_FLOOR.max(2 * self.contents.live_bytes()) {
            self.compact()?;
        }
        Ok(())
    }

    fn stage_record(&mut self, record: Record, out: &mut Vec<u8>) {
        // Older than what the log holds: nothing to write.
        if self
            .contents
            .records
            .get(record.key())
            .is_some_and(|held| held.version() > record.version())
        {
            return;
        }
        // The reader takes a body over MAX_BODY for a corrupt length and
        // ends the log there: write a removal instead.
        let record = if record.size().saturating_sub(RECORD_HEAD) > u64::from(MAX_BODY) {
            Record::Delete { key: record.key().to_owned(), version: record.version() }
        } else {
            record
        };
        if !self.rewrite {
            record.encode(out);
        }
        self.contents.apply(record);
    }

    /// Rewrites the log with the live records only (tombstones go: nothing
    /// older can be read back once the old log is replaced).
    fn compact(&mut self) -> io::Result<()> {
        // Until the new log is in place and open, a failure leaves the next
        // pass to try again.
        self.rewrite = true;
        self.contents.records.retain(|_, record| matches!(record, Record::Put { .. }));
        let tmp = self.dir.join(COMPACT_TMP);
        let mut out = BufWriter::with_capacity(64 * 1024, File::create(&tmp)?);
        out.write_all(MAGIC)?;
        let mut len = MAGIC.len() as u64;
        let mut buf = Vec::new();
        for record in self.contents.records.values() {
            buf.clear();
            record.encode(&mut buf);
            out.write_all(&buf)?;
            len += buf.len() as u64;
        }
        let file = out.into_inner().map_err(io::IntoInnerError::into_error)?;
        file.sync_all()?;
        fs::rename(&tmp, self.dir.join(LOG))?;
        // The rename is durable once the directory is.
        let _ = File::open(&self.dir).and_then(|dir| dir.sync_all());
        self.file = OpenOptions::new().append(true).open(self.dir.join(LOG))?;
        self.len = len;
        self.rewrite = false;
        Ok(())
    }

    fn clear(&mut self) -> io::Result<()> {
        self.contents = Contents::default();
        let cleared = self
            .file
            .set_len(0)
            .and_then(|()| self.file.write_all(MAGIC))
            .and_then(|()| self.file.sync_data());
        if let Err(error) = cleared {
            // The next pass writes the (empty) contents over the old log.
            self.rewrite = true;
            return Err(error);
        }
        self.len = MAGIC.len() as u64;
        self.rewrite = false;
        Ok(())
    }

    fn run(mut self, rx: Receiver<Message>) {
        while let Ok(first) = rx.recv() {
            let mut batch = Vec::new();
            let mut waiting: Vec<Sender<()>> = Vec::new();
            let mut message = Some(first);
            // Everything queued now goes in one write.
            while let Some(next) = message {
                match next {
                    Message::Batch(records) => batch.extend(records),
                    Message::Flush(done) => waiting.push(done),
                    Message::Clear(done) => {
                        batch.clear();
                        let _ = self.clear();
                        waiting.push(done);
                    }
                }
                message = rx.try_recv().ok();
            }
            // A failed write marks the log for a rewrite: the next pass (a
            // batch or a flush) writes everything, this batch included.
            let _ = self.write(batch);
            for done in waiting {
                let _ = done.send(());
            }
        }
    }
}

impl DiskWriter {
    /// Starts the writer on the log `open` returned.
    pub fn spawn(dir: &Path, file: File, len: u64, contents: Contents) -> io::Result<Self> {
        let (tx, rx) = mpsc::channel();
        let writer = Writer { dir: dir.to_path_buf(), file, len, contents, rewrite: false };
        let thread = std::thread::Builder::new()
            .name("cmux-workspaces-list-disk".into())
            .spawn(move || writer.run(rx))?;
        Ok(DiskWriter { tx: Some(tx), thread: Some(thread) })
    }

    /// Queues records; returns at once.
    pub fn write(&self, records: Vec<Record>) {
        if records.is_empty() {
            return;
        }
        if let Some(tx) = &self.tx {
            let _ = tx.send(Message::Batch(records));
        }
    }

    /// Waits until everything queued before this call is on disk.
    pub fn flush(&self) {
        let (done, wait) = mpsc::channel();
        if let Some(tx) = &self.tx
            && tx.send(Message::Flush(done)).is_ok()
        {
            let _ = wait.recv();
        }
    }

    /// Empties the log (sign-out), after the writes queued before it.
    pub fn clear(&self) {
        let (done, wait) = mpsc::channel();
        if let Some(tx) = &self.tx
            && tx.send(Message::Clear(done)).is_ok()
        {
            let _ = wait.recv();
        }
    }
}

impl Drop for DiskWriter {
    fn drop(&mut self) {
        // Closing the channel ends the loop after the queued batches are written.
        self.tx.take();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// Reads what a store directory holds (tests and tools; the store reads it
/// through [`open`]).
pub fn read(dir: &Path) -> io::Result<Contents> {
    read_log(&dir.join(LOG)).map(|(contents, _)| contents)
}

#[cfg(test)]
#[path = "disk_tests.rs"]
mod tests;
