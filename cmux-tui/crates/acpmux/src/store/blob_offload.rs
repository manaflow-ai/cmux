//! Content-addressed zstd blob offload for large string payloads in the event log.
//!
//! Long coordinator and subagent sessions often append repeated or large tool/command outputs,
//! diffs, logs, and payloads (`>= 16 KiB`) into `events/NNNNNN.ndjson`. Storing those strings
//! inline bloats hot NDJSON segments, WAL journal writes, and every scan/replay buffer.
//!
//! When enabled (on by default; `ACPMUX_BLOB_OFFLOAD_MIN_BYTES=0` disables), any string in
//! [`EventRecord::msg`] whose UTF-8 byte length is at least the configured threshold is:
//! 1. Hashed with BLAKE3 (32-byte digest, 64 lowercase hex characters).
//! 2. Compressed with zstd (content checksum enabled) and written atomically (temp file + rename)
//!    once to `<session>/blobs/<hh>/<blake3>.zst` (`0700` dirs, `0600` files via `home_fs`).
//!    Identical payloads skip compression and disk writes completely (100% idempotent dedup).
//! 3. Replaced in the serialized JSONL line with a compact structured blob reference carrying the
//!    BLAKE3 hash, original byte length, and bounded UTF-8 head/tail previews (`512 B` each):
//!    `{"$acpmuxBlob":1,"blake3":"...","rawBytes":N,"head":"...","tail":"..."}`.
//!
//! Reads stay 100% backward-compatible and lossless:
//! - Legacy inline records (and small records) contain no `"$acpmuxBlob":` marker and pay only a
//!   single SIMD `memmem` check with zero allocations or blob I/O.
//! - Lazy preview reads (`Store::scan_preview`, `Store::events_preview`, `Store::scan_heads`)
//!   read only the compact JSONL lines without decompressing any blobs, then callers can hydrate
//!   individual records or blobs on demand (`Store::hydrate_record`, `Store::read_blob`).
//! - Transparent full reads (`Store::scan`, `Store::events`, `Store::scan_back`, `Store::read_log`,
//!   `Store::scan_raw`, `RecordHead::record`) expand blob references back to their exact original
//!   UTF-8 strings, verifying both byte length and BLAKE3 digest on every decompression.

use super::log_line::Needle;
use super::{EventRecord, LocalStore, parse_record};
use anyhow::{Context, Result};
use serde_json::{Map, Value};
use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock};

/// Per-session directory beside `events/` holding content-addressed `.zst` blobs.
pub(crate) const BLOBS_DIR: &str = "blobs";

/// Default minimum UTF-8 string length (bytes) to offload into a content-addressed blob.
pub const DEFAULT_MIN_BYTES: usize = 16 * 1024;

/// Maximum UTF-8 bytes kept in the inline head preview of an offloaded string.
pub const PREVIEW_HEAD_BYTES: usize = 512;

/// Maximum UTF-8 bytes kept in the inline tail preview of an offloaded string.
pub const PREVIEW_TAIL_BYTES: usize = 512;

/// Zstd compression level used for offloaded blobs.
pub const DEFAULT_ZSTD_LEVEL: i32 = 3;

/// Safety cap against decompression bombs when reading a single blob (128 MiB).
const MAX_BLOB_BYTES: u64 = 128 * 1024 * 1024;

/// Environment variable configuring the minimum payload size (`0` / `off` / `false` disables).
pub const ENV_MIN_BYTES: &str = "ACPMUX_BLOB_OFFLOAD_MIN_BYTES";

const MARKER_KEY: &str = "$acpmuxBlob";
const MARKER_VERSION: u64 = 1;
const KEY_BLAKE3: &str = "blake3";
const KEY_RAW_BYTES: &str = "rawBytes";
const KEY_HEAD: &str = "head";
const KEY_TAIL: &str = "tail";

/// Fast SIMD needle used to skip hydration on lines that contain no blob references.
pub(super) static BLOB_MARKER: LazyLock<Needle> =
    LazyLock::new(|| Needle::new(b"\"$acpmuxBlob\":"));

/// Maximum number of decoded blobs kept in one scan's transient [`BlobReadCache`].
const READ_CACHE_MAX_ENTRIES: usize = 32;
/// Maximum total decoded bytes kept in one scan's transient [`BlobReadCache`] (4 MiB).
const READ_CACHE_MAX_BYTES: usize = 4 * 1024 * 1024;

/// Parsed metadata of an offloaded blob reference inside a JSONL event record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlobRef {
    pub blake3: String,
    pub raw_bytes: u64,
    pub head: String,
    pub tail: String,
}

/// Resolves the blob offload threshold from `ACPMUX_BLOB_OFFLOAD_MIN_BYTES` (default `16 KiB`).
#[cfg(not(test))]
pub fn min_bytes_from_env() -> usize {
    parse_min_bytes(std::env::var(ENV_MIN_BYTES).ok().as_deref())
}

/// Default threshold for a newly constructed [`super::LocalStore`]: `16 KiB` (or
/// `ACPMUX_BLOB_OFFLOAD_MIN_BYTES`) in production builds, and `0` in `cfg(test)` builds unless
/// `ACPMUX_BLOB_OFFLOAD_MIN_BYTES` or an explicit config override is set so existing store tests
/// that synthesize large strings to trigger segment rolls, compaction trims, or grow hooks keep
/// exercising their raw-line paths.
pub(crate) fn default_min_bytes() -> usize {
    #[cfg(test)]
    {
        std::env::var(ENV_MIN_BYTES).ok().map_or(0, |raw| parse_min_bytes(Some(&raw)))
    }
    #[cfg(not(test))]
    {
        min_bytes_from_env()
    }
}

/// Parses an env value into a minimum offload threshold (`0` disables offload).
pub(crate) fn parse_min_bytes(raw: Option<&str>) -> usize {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return DEFAULT_MIN_BYTES;
    };
    if matches!(raw, "0" | "off" | "false" | "OFF" | "FALSE") {
        return 0;
    }
    raw.parse::<usize>().unwrap_or(DEFAULT_MIN_BYTES)
}

/// Returns true iff `hex` is a valid 64-character lowercase ASCII hex BLAKE3 digest.
pub(crate) fn is_valid_blake3_hex(hex: &str) -> bool {
    hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Returns the bounded UTF-8 prefix of `s` of at most `max_bytes` bytes without splitting a char.
pub(crate) fn head_preview(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s.get(..end).unwrap_or_default()
}

/// Returns the bounded UTF-8 suffix of `s` of at most `max_bytes` bytes without splitting a char.
pub(crate) fn tail_preview(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut start = s.len().saturating_sub(max_bytes);
    while start < s.len() && !s.is_char_boundary(start) {
        start += 1;
    }
    s.get(start..).unwrap_or_default()
}

/// Builds the on-disk path `<session_dir>/blobs/<hh>/<blake3>.zst` after validating `blake3_hex`.
pub(crate) fn blob_path(session_dir: &Path, blake3_hex: &str) -> Result<PathBuf> {
    anyhow::ensure!(is_valid_blake3_hex(blake3_hex), "invalid blob digest {blake3_hex:?}");
    let bucket = blake3_hex.get(..2).unwrap_or("00");
    Ok(session_dir.join(BLOBS_DIR).join(bucket).join(format!("{blake3_hex}.zst")))
}

/// Parses `value` as a [`BlobRef`] iff it matches the exact `$acpmuxBlob` v1 object shape.
pub fn parse_blob_ref(value: &Value) -> Option<BlobRef> {
    let obj = value.as_object()?;
    if obj.len() != 5 {
        return None;
    }
    if obj.get(MARKER_KEY)?.as_u64()? != MARKER_VERSION {
        return None;
    }
    let blake3 = obj.get(KEY_BLAKE3)?.as_str()?;
    if !is_valid_blake3_hex(blake3) {
        return None;
    }
    let raw_bytes = obj.get(KEY_RAW_BYTES)?.as_u64()?;
    let head = obj.get(KEY_HEAD)?.as_str()?;
    let tail = obj.get(KEY_TAIL)?.as_str()?;
    Some(BlobRef {
        blake3: blake3.to_owned(),
        raw_bytes,
        head: head.to_owned(),
        tail: tail.to_owned(),
    })
}

/// Returns true iff `value` contains at least one `$acpmuxBlob` reference.
pub fn has_blob_refs(value: &Value) -> bool {
    match value {
        Value::Object(map) => {
            if parse_blob_ref(value).is_some() {
                return true;
            }
            map.values().any(has_blob_refs)
        }
        Value::Array(items) => items.iter().any(has_blob_refs),
        _ => false,
    }
}

/// Collects all referenced BLAKE3 digests inside `value` (in traversal order).
pub fn list_blob_hashes(value: &Value) -> Vec<String> {
    fn walk(value: &Value, out: &mut Vec<String>) {
        match value {
            Value::Object(map) => {
                if let Some(blob) = parse_blob_ref(value) {
                    out.push(blob.blake3);
                    return;
                }
                for v in map.values() {
                    walk(v, out);
                }
            }
            Value::Array(items) => {
                for item in items {
                    walk(item, out);
                }
            }
            _ => {}
        }
    }
    let mut out = Vec::new();
    walk(value, &mut out);
    out
}

/// Zero-allocation fast check: does `value` contain any string of at least `min_bytes`?
pub(super) fn has_large_string(value: &Value, min_bytes: usize) -> bool {
    if min_bytes == 0 {
        return false;
    }
    match value {
        Value::String(s) => s.len() >= min_bytes,
        Value::Array(items) => items.iter().any(|v| has_large_string(v, min_bytes)),
        Value::Object(map) => map.values().any(|v| has_large_string(v, min_bytes)),
        _ => false,
    }
}

struct ThreadEncoder {
    compressor: zstd::bulk::Compressor<'static>,
    buf: Vec<u8>,
}

impl ThreadEncoder {
    fn new() -> std::io::Result<Self> {
        let mut compressor = zstd::bulk::Compressor::new(DEFAULT_ZSTD_LEVEL)?;
        compressor.include_checksum(true)?;
        Ok(Self { compressor, buf: Vec::new() })
    }

    fn compress(&mut self, raw: &[u8]) -> std::io::Result<Vec<u8>> {
        let bound = zstd::zstd_safe::compress_bound(raw.len());
        if self.buf.len() < bound {
            self.buf.resize(bound, 0);
        }
        let n = self.compressor.compress_to_buffer(raw, &mut self.buf)?;
        Ok(self.buf.get(..n).unwrap_or_default().to_vec())
    }
}

thread_local! {
    static ENCODER: RefCell<Option<ThreadEncoder>> = const { RefCell::new(None) };
}

fn compress_zstd_checksummed(raw: &[u8]) -> std::io::Result<Vec<u8>> {
    ENCODER.with(|slot| {
        let mut guard = slot.borrow_mut();
        if guard.is_none() {
            *guard = Some(ThreadEncoder::new()?);
        }
        match guard.as_mut() {
            Some(enc) => enc.compress(raw),
            None => Err(std::io::Error::other("zstd encoder unavailable")),
        }
    })
}

fn unique_tmp_path(dst: &Path) -> PathBuf {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let name = dst.file_name().unwrap_or_default().to_string_lossy();
    dst.with_file_name(format!("{name}.tmp-{}-{n}", std::process::id()))
}

fn blob_ref_value(blake3_hex: &str, payload: &str) -> Value {
    let mut map = Map::with_capacity(5);
    map.insert(MARKER_KEY.to_owned(), Value::from(MARKER_VERSION));
    map.insert(KEY_BLAKE3.to_owned(), Value::String(blake3_hex.to_owned()));
    map.insert(KEY_RAW_BYTES.to_owned(), Value::from(payload.len() as u64));
    map.insert(
        KEY_HEAD.to_owned(),
        Value::String(head_preview(payload, PREVIEW_HEAD_BYTES).to_owned()),
    );
    map.insert(
        KEY_TAIL.to_owned(),
        Value::String(tail_preview(payload, PREVIEW_TAIL_BYTES).to_owned()),
    );
    Value::Object(map)
}

/// Writes `payload` once to `<session_dir>/blobs/<hh>/<blake3>.zst` (atomic temp+rename,
/// idempotent if already present) and returns its inline JSON reference object.
pub(super) fn put_blob(session_dir: &Path, payload: &str) -> Result<Value> {
    let hash = blake3::hash(payload.as_bytes());
    let hex = hash.to_hex();
    let hex_str = hex.as_str();
    let bucket = hex_str.get(..2).unwrap_or("00");
    let blobs_root = session_dir.join(BLOBS_DIR);
    let bucket_dir = blobs_root.join(bucket);
    let dst = bucket_dir.join(format!("{hex_str}.zst"));

    // Idempotent fast path: identical content already stored on disk.
    if crate::home_fs::try_exists_nofollow(&dst)
        .with_context(|| format!("check blob {}", dst.display()))?
    {
        return Ok(blob_ref_value(hex_str, payload));
    }

    let compressed = compress_zstd_checksummed(payload.as_bytes())
        .with_context(|| format!("compress blob {hex_str}"))?;

    crate::config::private_state_dir(session_dir)?;
    crate::config::private_state_dir(&blobs_root)?;
    crate::config::private_state_dir(&bucket_dir)?;

    let tmp = unique_tmp_path(&dst);
    let write_res = (|| -> std::io::Result<()> {
        let mut file = crate::home_fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(&compressed)?;
        file.flush()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = crate::home_fs::remove_file(&tmp);
        return Err(e).with_context(|| format!("write blob temp {}", tmp.display()));
    }

    match crate::home_fs::rename(&tmp, &dst) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            // Concurrent identical write won the race on platforms where rename does not replace.
            let _ = crate::home_fs::remove_file(&tmp);
        }
        Err(e) => {
            let _ = crate::home_fs::remove_file(&tmp);
            return Err(e).with_context(|| format!("commit blob {}", dst.display()));
        }
    }

    Ok(blob_ref_value(hex_str, payload))
}

fn offload_value(session_dir: &Path, value: &Value, min_bytes: usize) -> Result<Value> {
    match value {
        Value::String(s) if s.len() >= min_bytes => put_blob(session_dir, s),
        Value::Array(items) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                out.push(offload_value(session_dir, item, min_bytes)?);
            }
            Ok(Value::Array(out))
        }
        Value::Object(map) => {
            let mut out = Map::with_capacity(map.len());
            for (k, v) in map {
                out.insert(k.clone(), offload_value(session_dir, v, min_bytes)?);
            }
            Ok(Value::Object(out))
        }
        other => Ok(other.clone()),
    }
}

/// Serializes `record` as a single JSON line (without trailing newline) into `out`, offloading
/// any string in `record.msg` of length `>= min_bytes` into `<session_dir>/blobs/` first.
pub(super) fn offload_record_to_writer(
    session_dir: &Path,
    record: &EventRecord,
    min_bytes: usize,
    out: &mut Vec<u8>,
) -> Result<()> {
    if min_bytes == 0 || !has_large_string(&record.msg, min_bytes) {
        serde_json::to_writer(out, record)?;
        return Ok(());
    }
    let offloaded = EventRecord {
        seq: record.seq,
        at: record.at,
        dir: record.dir.clone(),
        kind: record.kind.clone(),
        msg: offload_value(session_dir, &record.msg, min_bytes)?,
        host_seq: record.host_seq,
    };
    serde_json::to_writer(out, &offloaded)?;
    Ok(())
}

/// Serializes `record` as a single JSON line (without trailing newline), offloading any string in
/// `record.msg` of length `>= min_bytes` into `<session_dir>/blobs/` first.
pub(super) fn offload_record_to_line(
    session_dir: &Path,
    record: &EventRecord,
    min_bytes: usize,
) -> Result<String> {
    if min_bytes == 0 || !has_large_string(&record.msg, min_bytes) {
        return Ok(serde_json::to_string(record)?);
    }
    let offloaded = EventRecord {
        seq: record.seq,
        at: record.at,
        dir: record.dir.clone(),
        kind: record.kind.clone(),
        msg: offload_value(session_dir, &record.msg, min_bytes)?,
        host_seq: record.host_seq,
    };
    Ok(serde_json::to_string(&offloaded)?)
}

/// Reads and verifies one content-addressed blob from `<session_dir>/blobs/<hh>/<blake3>.zst`.
pub(super) fn read_blob_str(
    session_dir: &Path,
    blake3_hex: &str,
    expected_raw_bytes: Option<u64>,
) -> Result<String> {
    check_claimed_size(blake3_hex, expected_raw_bytes)?;
    let path = blob_path(session_dir, blake3_hex)?;
    let file = crate::home_fs::private_state_file(&path)
        .with_context(|| format!("open blob {} ({blake3_hex})", path.display()))?;
    decode_blob(file, blake3_hex, expected_raw_bytes)
}

fn check_claimed_size(blake3_hex: &str, expected_raw_bytes: Option<u64>) -> Result<()> {
    if let Some(want) = expected_raw_bytes {
        anyhow::ensure!(
            want <= MAX_BLOB_BYTES,
            "blob {blake3_hex} claims {want} bytes, exceeding limit {MAX_BLOB_BYTES}"
        );
    }
    Ok(())
}

/// The blob in `file`, decompressed and checked against its digest and its claimed size.
fn decode_blob(
    file: std::fs::File,
    blake3_hex: &str,
    expected_raw_bytes: Option<u64>,
) -> Result<String> {
    let decoder = zstd::stream::read::Decoder::new(file)
        .with_context(|| format!("decode zstd header of blob {blake3_hex}"))?;
    let cap =
        expected_raw_bytes.and_then(|n| usize::try_from(n).ok()).map_or(0, |n| n.min(1024 * 1024));
    let mut decoded = Vec::with_capacity(cap);
    decoder
        .take(MAX_BLOB_BYTES.saturating_add(1))
        .read_to_end(&mut decoded)
        .with_context(|| format!("decompress blob {blake3_hex}"))?;
    anyhow::ensure!(
        (decoded.len() as u64) <= MAX_BLOB_BYTES,
        "blob {blake3_hex} exceeded maximum decoded size {MAX_BLOB_BYTES}"
    );
    if let Some(want) = expected_raw_bytes {
        anyhow::ensure!(
            decoded.len() as u64 == want,
            "blob {blake3_hex} decoded to {} bytes, expected {want}",
            decoded.len()
        );
    }
    let actual = blake3::hash(&decoded);
    anyhow::ensure!(
        actual.to_hex().as_str() == blake3_hex,
        "blob {blake3_hex} digest mismatch: got {}",
        actual.to_hex()
    );
    String::from_utf8(decoded).with_context(|| format!("blob {blake3_hex} is not valid UTF-8"))
}

/// Transient per-scan bounded cache of decompressed blobs so repeated outputs within a single
/// scan/replay pass are decompressed and verified once without retaining daemon memory.
#[derive(Default)]
pub(super) struct BlobReadCache {
    map: HashMap<String, Arc<str>>,
    order: VecDeque<String>,
    bytes: usize,
    dirs: BlobDirs,
}

/// A scan's blob folders, held once and each blob opened from its bucket's descriptor
/// (`home_fs::PrivateDir`): opened by path, every blob walked the whole path from the held home,
/// one `openat` a component, and a long Codex chat read back whole spent a third of its page
/// reads in those walks (2026-12-18, 01a2874e: 433 of 3,206 samples in `home_fs::unix::open`).
/// The same checks hold: no symlink is followed, each file is checked as the user's own.
#[derive(Default)]
struct BlobDirs {
    /// `<session_dir>/blobs`, once opened; an error opening it is not kept (each read says it).
    root: Option<crate::home_fs::PrivateDir>,
    buckets: HashMap<String, crate::home_fs::PrivateDir>,
}

impl BlobDirs {
    fn read(
        &mut self,
        session_dir: &Path,
        blake3_hex: &str,
        expected_raw_bytes: Option<u64>,
    ) -> Result<String> {
        check_claimed_size(blake3_hex, expected_raw_bytes)?;
        let path = blob_path(session_dir, blake3_hex)?;
        // A digest's first byte names its bucket: at most 256 are held.
        let bucket = blake3_hex.get(..2).unwrap_or("00");
        let root = match &mut self.root {
            Some(root) => root,
            empty => empty.insert(crate::home_fs::PrivateDir::open(&session_dir.join(BLOBS_DIR))?),
        };
        let dir = match self.buckets.entry(bucket.to_owned()) {
            std::collections::hash_map::Entry::Occupied(held) => held.into_mut(),
            std::collections::hash_map::Entry::Vacant(slot) => {
                slot.insert(root.child(std::ffi::OsStr::new(bucket))?)
            }
        };
        let name = format!("{blake3_hex}.zst");
        let file = dir
            .private_file(std::ffi::OsStr::new(&name))
            .with_context(|| format!("open blob {} ({blake3_hex})", path.display()))?;
        decode_blob(file, blake3_hex, expected_raw_bytes)
    }
}

impl BlobReadCache {
    fn get_or_read(
        &mut self,
        session_dir: &Path,
        blake3_hex: &str,
        expected_raw_bytes: Option<u64>,
    ) -> Result<Arc<str>> {
        if let Some(hit) = self.map.get(blake3_hex) {
            return Ok(Arc::clone(hit));
        }
        let text = self.dirs.read(session_dir, blake3_hex, expected_raw_bytes)?;
        let len = text.len();
        let arc: Arc<str> = Arc::from(text);
        if len <= READ_CACHE_MAX_BYTES {
            while self.map.len() >= READ_CACHE_MAX_ENTRIES
                || self.bytes.saturating_add(len) > READ_CACHE_MAX_BYTES
            {
                let Some(evict) = self.order.pop_front() else {
                    break;
                };
                if let Some(old) = self.map.remove(&evict) {
                    self.bytes = self.bytes.saturating_sub(old.len());
                }
            }
            self.bytes = self.bytes.saturating_add(len);
            self.order.push_back(blake3_hex.to_owned());
            self.map.insert(blake3_hex.to_owned(), Arc::clone(&arc));
        }
        Ok(arc)
    }
}

/// Hydrates all `$acpmuxBlob` references inside `value` in place, returning the number hydrated.
pub(super) fn hydrate_value(
    session_dir: &Path,
    value: &mut Value,
    cache: Option<&mut BlobReadCache>,
) -> Result<usize> {
    fn walk(
        session_dir: &Path,
        value: &mut Value,
        cache: &mut Option<&mut BlobReadCache>,
    ) -> Result<usize> {
        if let Some(blob) = parse_blob_ref(value) {
            let text = match cache.as_deref_mut() {
                Some(c) => {
                    c.get_or_read(session_dir, &blob.blake3, Some(blob.raw_bytes))?.to_string()
                }
                None => read_blob_str(session_dir, &blob.blake3, Some(blob.raw_bytes))?,
            };
            *value = Value::String(text);
            return Ok(1);
        }
        match value {
            Value::Array(items) => {
                let mut count = 0;
                for item in items {
                    count += walk(session_dir, item, cache)?;
                }
                Ok(count)
            }
            Value::Object(map) => {
                let mut count = 0;
                for v in map.values_mut() {
                    count += walk(session_dir, v, cache)?;
                }
                Ok(count)
            }
            _ => Ok(0),
        }
    }
    let mut cache = cache;
    walk(session_dir, value, &mut cache)
}

/// Hydrates all `$acpmuxBlob` references inside `record.msg` in place.
pub(super) fn hydrate_record_with_cache(
    session_dir: &Path,
    record: &mut EventRecord,
    cache: Option<&mut BlobReadCache>,
) -> Result<usize> {
    hydrate_value(session_dir, &mut record.msg, cache)
}

/// Outcome of parsing a JSONL line and hydrating any `$acpmuxBlob` references.
pub(super) enum ParsedLine {
    Ok(EventRecord),
    MalformedJson(serde_json::Error),
    HydrateErr(anyhow::Error),
}

/// Parses one JSONL line and hydrates any `$acpmuxBlob` references. Lines without the marker
/// skip hydration completely.
pub(super) fn parse_record_hydrated(
    session_dir: &Path,
    line: &[u8],
    cache: Option<&mut BlobReadCache>,
) -> ParsedLine {
    let mut rec = match parse_record(line) {
        Ok(rec) => rec,
        Err(e) => return ParsedLine::MalformedJson(e),
    };
    if BLOB_MARKER.in_line(line)
        && let Err(e) = hydrate_record_with_cache(session_dir, &mut rec, cache)
    {
        return ParsedLine::HydrateErr(e);
    }
    ParsedLine::Ok(rec)
}

/// Hydrates a raw JSONL line (without trailing newline) if it contains `$acpmuxBlob` references.
/// Returns `Ok(None)` when the line has no blob references so callers can copy it verbatim.
pub(super) fn hydrate_line_bytes(
    session_dir: &Path,
    line: &[u8],
    cache: Option<&mut BlobReadCache>,
) -> Result<Option<Vec<u8>>> {
    if !BLOB_MARKER.in_line(line) {
        return Ok(None);
    }
    let trimmed = line.strip_suffix(b"\n").unwrap_or(line);
    let Ok(mut rec) = parse_record(trimmed) else {
        return Ok(None);
    };
    let count = hydrate_record_with_cache(session_dir, &mut rec, cache)?;
    if count == 0 {
        return Ok(None);
    }
    let out = serde_json::to_vec(&rec)?;
    Ok(Some(out))
}

/// Parses and hydrates one line during a kind-index scan (`store/kind_index.rs`).
pub(super) fn parse_kind_scan_line(
    path: &Path,
    line: &[u8],
    strict: bool,
) -> Result<Option<EventRecord>> {
    match path.parent().and_then(Path::parent) {
        Some(dir) => match parse_record_hydrated(dir, line, None) {
            ParsedLine::Ok(rec) => Ok(Some(rec)),
            ParsedLine::MalformedJson(e) if strict => {
                anyhow::bail!("{}: a record could not be read: {e}", path.display())
            }
            ParsedLine::MalformedJson(_) => Ok(None),
            ParsedLine::HydrateErr(e) => {
                anyhow::bail!("{}: failed to hydrate offloaded blob: {e:#}", path.display())
            }
        },
        None => match parse_record(line) {
            Ok(rec) => Ok(Some(rec)),
            Err(e) if strict => {
                anyhow::bail!("{}: a record could not be read: {e}", path.display())
            }
            Err(_) => Ok(None),
        },
    }
}

/// Per-scan state for hydrating offloaded blobs during `scan_back_in` (`store/kind_index.rs`).
pub(super) struct ScanBackBlobs {
    session_dir: PathBuf,
    cache: RefCell<BlobReadCache>,
    err: RefCell<Option<anyhow::Error>>,
}

impl ScanBackBlobs {
    pub(super) fn new(session_dir: PathBuf) -> Self {
        Self { session_dir, cache: Default::default(), err: Default::default() }
    }

    pub(super) fn parse(&self, line: &[u8], done: &std::cell::Cell<bool>) -> Option<EventRecord> {
        match parse_record_hydrated(&self.session_dir, line, Some(&mut self.cache.borrow_mut())) {
            ParsedLine::Ok(rec) => Some(rec),
            ParsedLine::MalformedJson(_) => None,
            ParsedLine::HydrateErr(e) => {
                *self.err.borrow_mut() = Some(e);
                done.set(true);
                None
            }
        }
    }

    pub(super) fn finish(&self) -> Result<()> {
        self.err.borrow_mut().take().map_or(Ok(()), Err)
    }
}

impl LocalStore {
    /// Overrides the minimum string length (bytes) offloaded to `<session>/blobs/` (`0` disables).
    pub fn with_blob_offload_min_bytes(self, min_bytes: usize) -> Self {
        self.set_blob_offload_min_bytes(min_bytes);
        self
    }

    /// Updates the minimum string length (bytes) offloaded to `<session>/blobs/` (`0` disables).
    pub fn set_blob_offload_min_bytes(&self, min_bytes: usize) {
        self.blob_offload_min_bytes.store(min_bytes, std::sync::atomic::Ordering::Relaxed);
    }

    /// Current minimum string length (bytes) offloaded to `<session>/blobs/` (`0` disables).
    pub fn blob_offload_min_bytes(&self) -> usize {
        self.blob_offload_min_bytes.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Serializes `record` as a newline-terminated JSON line, offloading any string `>= threshold`
    /// into `<session>/blobs/<hh>/<blake3>.zst` first. Refuses when the store is sealed.
    pub(super) fn encode_record_line(&self, id: &str, record: &EventRecord) -> Result<String> {
        let _open = self.writable()?;
        let min_bytes = self.blob_offload_min_bytes();
        let mut line = offload_record_to_line(&self.dir(id), record, min_bytes)?;
        line.push('\n');
        Ok(line)
    }

    /// Serializes `record` as a newline-terminated JSON line directly into `out`, offloading any
    /// string `>= threshold` into `<session>/blobs/<hh>/<blake3>.zst` first. Refuses when the
    /// store is sealed.
    pub(super) fn encode_record_line_into(
        &self,
        id: &str,
        record: &EventRecord,
        out: &mut Vec<u8>,
    ) -> Result<()> {
        let _open = self.writable()?;
        let min_bytes = self.blob_offload_min_bytes();
        offload_record_to_writer(&self.dir(id), record, min_bytes, out)?;
        out.push(b'\n');
        Ok(())
    }

    /// Whether chat `id` has an on-disk `blobs/` directory.
    pub(super) fn session_has_blobs(&self, id: &str) -> bool {
        crate::home_fs::try_exists_nofollow(self.dir(id).join(BLOBS_DIR)).unwrap_or(false)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "blob_offload_tests.rs"]
mod tests;
