//! Append-only JSONL file writer with size rotation, persistent append handle,
//! incremental cross-process tailing, and merged reader across
//! `daemon-actions*.jsonl` and `app-actions*.jsonl`.

use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use super::{ActionQuery, ActionRecord, format_iso8601_utc_ms};

pub const DAEMON_FILE_STEM: &str = "daemon-actions";
pub const APP_FILE_STEM: &str = "app-actions";
pub const DEFAULT_MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;
pub const DEFAULT_MAX_ROTATED_FILES: usize = 4;

#[derive(Debug, Clone, Copy)]
pub struct RotationConfig {
    pub max_file_bytes: u64,
    pub max_rotated_files: usize,
}

impl Default for RotationConfig {
    fn default() -> Self {
        Self {
            max_file_bytes: DEFAULT_MAX_FILE_BYTES,
            max_rotated_files: DEFAULT_MAX_ROTATED_FILES,
        }
    }
}

pub fn active_path(dir: &Path, stem: &str) -> PathBuf {
    dir.join(format!("{stem}.jsonl"))
}

pub fn rotated_path(dir: &Path, stem: &str, index: usize) -> PathBuf {
    dir.join(format!("{stem}.{index}.jsonl"))
}

/// Returns existing segment files for `stem` from oldest to newest.
pub fn segments_oldest_first(dir: &Path, stem: &str, max_rotated: usize) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    for idx in (1..=max_rotated).rev() {
        let candidate = rotated_path(dir, stem, idx);
        if candidate.is_file() {
            paths.push(candidate);
        }
    }
    let active = active_path(dir, stem);
    if active.is_file() {
        paths.push(active);
    }
    paths
}

/// Persistent size-rotating NDJSON writer owned exclusively by the background
/// writer thread. Keeps the active append handle open across batches so each
/// flush is a single `write_all` without per-batch `stat`/`open`/`close`.
pub struct RotatingWriter {
    dir: PathBuf,
    stem: &'static str,
    config: RotationConfig,
    file: Option<File>,
    current_len: u64,
    dir_ready: bool,
    chunk: Vec<u8>,
}

impl RotatingWriter {
    pub fn new(dir: PathBuf, stem: &'static str, config: RotationConfig) -> Self {
        Self {
            dir,
            stem,
            config,
            file: None,
            current_len: 0,
            dir_ready: false,
            chunk: Vec::with_capacity(8192),
        }
    }

    fn ensure_open(&mut self) -> std::io::Result<()> {
        if self.file.is_some() {
            return Ok(());
        }
        if !self.dir_ready {
            fs::create_dir_all(&self.dir)?;
            self.dir_ready = true;
        }
        let path = active_path(&self.dir, self.stem);
        let file = OpenOptions::new().create(true).append(true).open(&path)?;
        self.current_len = file.metadata().map(|m| m.len()).unwrap_or(0);
        self.file = Some(file);
        Ok(())
    }

    fn flush_chunk(&mut self) -> std::io::Result<()> {
        if self.chunk.is_empty() {
            return Ok(());
        }
        self.ensure_open()?;
        if let Some(file) = self.file.as_mut()
            && let Err(err) = file.write_all(&self.chunk)
        {
            self.file = None;
            return Err(err);
        }
        self.chunk.clear();
        Ok(())
    }

    /// Formats missing timestamps off the caller thread, encodes NDJSON, and
    /// appends `records`, rotating whenever adding the next line would cross
    /// `config.max_file_bytes`.
    pub fn append_batch(&mut self, records: &mut [ActionRecord]) -> std::io::Result<()> {
        if records.is_empty() {
            return Ok(());
        }
        self.ensure_open()?;
        self.chunk.clear();
        for record in records.iter_mut() {
            if record.at.is_empty() {
                record.at = format_iso8601_utc_ms(record.at_ms);
            }
            let Ok(line) = serde_json::to_vec(record) else {
                continue;
            };
            let line_len = (line.len() + 1) as u64;
            if self.current_len > 0
                && self.current_len.saturating_add(line_len) > self.config.max_file_bytes
            {
                self.flush_chunk()?;
                self.file = None;
                rotate(&self.dir, self.stem, self.config.max_rotated_files)?;
                self.current_len = 0;
                self.ensure_open()?;
            }
            self.chunk.extend_from_slice(&line);
            self.chunk.push(b'\n');
            self.current_len = self.current_len.saturating_add(line_len);
        }
        self.flush_chunk()
    }
}

/// Appends a batch of NDJSON records to `<dir>/<stem>.jsonl`, rotating whenever
/// adding the next record would exceed `config.max_file_bytes`.
pub fn append_batch(
    dir: &Path,
    stem: &str,
    records: &[ActionRecord],
    config: RotationConfig,
) -> std::io::Result<()> {
    if records.is_empty() {
        return Ok(());
    }
    fs::create_dir_all(dir)?;
    let path = active_path(dir, stem);
    let mut current_len = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
    let mut chunk = Vec::with_capacity(records.len().saturating_mul(192));

    let flush_chunk = |buf: &mut Vec<u8>| -> std::io::Result<()> {
        if buf.is_empty() {
            return Ok(());
        }
        let file = OpenOptions::new().create(true).append(true).open(&path)?;
        let mut writer = BufWriter::new(file);
        writer.write_all(buf)?;
        writer.flush()?;
        buf.clear();
        Ok(())
    };

    for record in records {
        let Ok(line) = serde_json::to_vec(record) else {
            continue;
        };
        let line_len = (line.len() + 1) as u64;
        if current_len > 0 && current_len.saturating_add(line_len) > config.max_file_bytes {
            flush_chunk(&mut chunk)?;
            rotate(dir, stem, config.max_rotated_files)?;
            current_len = 0;
        }
        chunk.extend_from_slice(&line);
        chunk.push(b'\n');
        current_len = current_len.saturating_add(line_len);
    }
    flush_chunk(&mut chunk)
}

fn rotate(dir: &Path, stem: &str, max_rotated: usize) -> std::io::Result<()> {
    if max_rotated == 0 {
        let active = active_path(dir, stem);
        if active.exists() {
            let _ = fs::remove_file(&active);
        }
        return Ok(());
    }
    let oldest = rotated_path(dir, stem, max_rotated);
    if oldest.exists() {
        let _ = fs::remove_file(&oldest);
    }
    for idx in (1..max_rotated).rev() {
        let src = rotated_path(dir, stem, idx);
        let dst = rotated_path(dir, stem, idx + 1);
        if src.exists() {
            let _ = fs::rename(&src, &dst);
        }
    }
    let active = active_path(dir, stem);
    if active.exists() {
        fs::rename(&active, rotated_path(dir, stem, 1))?;
    }
    Ok(())
}

/// Cursor for O(1) incremental tailing of the macOS app's `app-actions.jsonl`.
#[derive(Debug, Default)]
pub struct AppTailState {
    pub initialized: bool,
    pub inode: u64,
    pub offset: u64,
    pub modified: Option<SystemTime>,
}

#[cfg(unix)]
fn file_inode(meta: &fs::Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    meta.ino()
}

#[cfg(not(unix))]
fn file_inode(_meta: &fs::Metadata) -> u64 {
    0
}

/// Reads only newly appended lines from `<dir>/app-actions.jsonl` (O(1) single
/// `stat` with zero file opens/reads when unchanged). If the app rotated the
/// file since the last check, reads `app-actions.1.jsonl` + `app-actions.jsonl`
/// cleanly so no user close is ever missed across rotation boundaries.
pub fn read_app_records_incremental(
    dir: &Path,
    tail: &mut AppTailState,
    max_rotated: usize,
) -> Vec<ActionRecord> {
    let active = active_path(dir, APP_FILE_STEM);
    let Ok(meta) = fs::metadata(&active) else {
        return Vec::new();
    };
    let inode = file_inode(&meta);
    let len = meta.len();
    let modified = meta.modified().ok();

    if tail.initialized && tail.inode == inode && len == tail.offset && modified == tail.modified {
        return Vec::new();
    }

    let mut out = Vec::new();
    if tail.initialized && tail.inode == inode && len > tail.offset {
        if let Ok(mut file) = File::open(&active)
            && file.seek(SeekFrom::Start(tail.offset)).is_ok()
        {
            let to_read = usize::try_from(len.saturating_sub(tail.offset)).unwrap_or(0);
            let mut buf = Vec::with_capacity(to_read);
            if file.read_to_end(&mut buf).is_ok() {
                let consumed = parse_complete_lines(&buf, &mut out);
                tail.offset = tail.offset.saturating_add(consumed as u64);
                tail.modified = modified;
                return out;
            }
        }
    }

    // First sync or rotation/replacement: scan rotated.1 (if present) + active from 0.
    if tail.initialized && max_rotated > 0 {
        let prev = rotated_path(dir, APP_FILE_STEM, 1);
        if prev.is_file() {
            read_file_into(&prev, &mut out);
        }
    }
    let consumed = read_file_counting_complete(&active, &mut out);
    tail.initialized = true;
    tail.inode = inode;
    tail.offset = consumed;
    tail.modified = modified;
    out
}

/// Initializes `tail` to the current end of `app-actions.jsonl` after an
/// initial full-directory load on daemon startup.
pub fn init_app_tail_to_current(dir: &Path) -> AppTailState {
    let active = active_path(dir, APP_FILE_STEM);
    let Ok(meta) = fs::metadata(&active) else {
        return AppTailState { initialized: true, inode: 0, offset: 0, modified: None };
    };
    AppTailState {
        initialized: true,
        inode: file_inode(&meta),
        offset: meta.len(),
        modified: meta.modified().ok(),
    }
}

fn parse_complete_lines(buf: &[u8], out: &mut Vec<ActionRecord>) -> usize {
    let Some(last_nl) = buf.iter().rposition(|&b| b == b'\n') else {
        return 0;
    };
    let complete = match buf.get(..=last_nl) {
        Some(slice) => slice,
        None => return 0,
    };
    for line in complete.split(|&b| b == b'\n') {
        let Ok(text) = std::str::from_utf8(line) else {
            continue;
        };
        let trimmed = text.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(record) = serde_json::from_str::<ActionRecord>(trimmed) {
            out.push(record.sanitized());
        }
    }
    last_nl.saturating_add(1)
}

fn read_file_counting_complete(path: &Path, out: &mut Vec<ActionRecord>) -> u64 {
    let Ok(mut file) = File::open(path) else {
        return 0;
    };
    let mut buf = Vec::new();
    if file.read_to_end(&mut buf).is_err() {
        return 0;
    }
    parse_complete_lines(&buf, out) as u64
}

/// Reads and parses all valid JSONL records from both `app-actions*.jsonl` and
/// `daemon-actions*.jsonl` in `dir`. Corrupt or truncated lines are skipped.
pub fn read_all_from_dir(dir: &Path, max_rotated: usize) -> Vec<ActionRecord> {
    let mut out = Vec::new();
    for stem in [APP_FILE_STEM, DAEMON_FILE_STEM] {
        for path in segments_oldest_first(dir, stem, max_rotated) {
            read_file_into(&path, &mut out);
        }
    }
    out.sort_by_key(|record| (record.at_ms, record.seq));
    out
}

pub fn disk_bytes_in_dir(dir: &Path, max_rotated: usize) -> u64 {
    let mut total = 0u64;
    for stem in [APP_FILE_STEM, DAEMON_FILE_STEM] {
        for path in segments_oldest_first(dir, stem, max_rotated) {
            total = total.saturating_add(fs::metadata(path).map(|m| m.len()).unwrap_or(0));
        }
    }
    total
}

fn read_file_into(path: &Path, out: &mut Vec<ActionRecord>) {
    let Ok(file) = File::open(path) else {
        return;
    };
    let reader = BufReader::new(file);
    for line in reader.lines() {
        let Ok(line) = line else {
            break;
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(record) = serde_json::from_str::<ActionRecord>(trimmed) {
            out.push(record.sanitized());
        }
    }
}

/// Applies `query` filters and `limit` (keeping the newest `limit` matching
/// records in oldest-first chronological order).
pub fn filter_records(records: Vec<ActionRecord>, query: &ActionQuery) -> Vec<ActionRecord> {
    let mut filtered: Vec<ActionRecord> =
        records.into_iter().filter(|record| query.matches(record)).collect();
    filtered.sort_by_key(|record| (record.at_ms, record.seq));
    if let Some(limit) = query.limit {
        let capped = limit.clamp(1, 5000);
        if filtered.len() > capped {
            let drain_end = filtered.len().saturating_sub(capped);
            filtered.drain(..drain_end);
        }
    }
    filtered
}
