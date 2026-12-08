//! Append-only JSONL file writer with size rotation and merged reader across
//! `daemon-actions*.jsonl` and `app-actions*.jsonl`.

use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};

use super::{ActionQuery, ActionRecord};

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
