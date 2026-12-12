//! The output a terminal printed last, handed from an owner that stops to
//! the next one (RFD 0082 path 4). A client that read a terminal's stream up
//! to offset `a` while the old owner had recorded up to `b` asks the new
//! owner for `a..`: the new owner's stream resumes at `b` (the stored
//! snapshot or tail end), and without these bytes `a..b` was a hole in every
//! view that followed the stream across the handoff (the handoff gap test
//! measured 11 to 190 lines per take-over).
//!
//! File: `<terminal id>.handoff` = `CMUXHAND1\n` + one JSON line
//! (`generation`, `start`: the stream offset of the first byte) + the raw
//! bytes: the old owner's in-memory tail (at most
//! [`super::OUTPUT_TAIL_BYTES`]), written at shutdown after its last pass,
//! never for a private terminal. The next start reads every such file once
//! and removes it; a log that resumes exactly at a file's end starts with
//! its bytes in memory, any other file is dropped.

use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::resource::TerminalPublicId;

const MAGIC: &[u8] = b"CMUXHAND1\n";
const SUFFIX: &str = "handoff";
const STAGED_SUFFIX: &str = "handoff.new";
/// A file larger than this is not read back (corrupt or foreign).
const MAX_FILE_BYTES: u64 = 2 * super::OUTPUT_TAIL_BYTES as u64;

/// One terminal's handed bytes: generation, stream offset of the first byte, bytes.
pub(super) type Handed = (String, u64, Vec<u8>);

fn path(directory: &Path, terminal_id: &TerminalPublicId, suffix: &str) -> PathBuf {
    directory.join(format!("{}.{suffix}", terminal_id.as_str()))
}

/// Write terminal `terminal_id`'s last output (`bytes` from stream offset
/// `start` of `generation`). Written whole beside the file and renamed, so a
/// reader never sees part of one. No fsync: a handoff is a process exit, not
/// a crash, and a lost file only costs the hole it closes.
pub(super) fn write(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    start: u64,
    bytes: &[u8],
) -> anyhow::Result<()> {
    let staged = path(directory, terminal_id, STAGED_SUFFIX);
    let mut content = MAGIC.to_vec();
    serde_json::to_writer(
        &mut content,
        &serde_json::json!({"generation": generation, "start": start}),
    )?;
    content.push(b'\n');
    content.extend_from_slice(bytes);
    let mut file = fs::File::create(&staged)?;
    file.write_all(&content)?;
    drop(file);
    fs::rename(&staged, path(directory, terminal_id, SUFFIX))?;
    Ok(())
}

fn read(file: &Path) -> Option<Handed> {
    if fs::metadata(file).ok()?.len() > MAX_FILE_BYTES {
        return None;
    }
    let content = fs::read(file).ok()?;
    let rest = content.strip_prefix(MAGIC)?;
    let newline = rest.iter().position(|byte| *byte == b'\n')?;
    let header: serde_json::Value = serde_json::from_slice(&rest[..newline]).ok()?;
    let generation = header.get("generation")?.as_str()?.to_owned();
    let start = header.get("start")?.as_u64()?;
    Some((generation, start, rest[newline + 1..].to_vec()))
}

/// Every handed file in `directory`, read and removed (once, at start). A
/// staged file a cut write left is removed unread.
pub(super) fn take_all(directory: &Path) -> HashMap<TerminalPublicId, Handed> {
    let Ok(entries) = fs::read_dir(directory) else { return HashMap::new() };
    let mut handed = HashMap::new();
    for entry in entries.flatten() {
        let file = entry.path();
        let Some(name) = file.file_name().and_then(|name| name.to_str()) else { continue };
        if name.ends_with(&format!(".{STAGED_SUFFIX}")) {
            let _ = fs::remove_file(&file);
            continue;
        }
        let Some(stem) = name.strip_suffix(&format!(".{SUFFIX}")) else { continue };
        let read = read(&file);
        let _ = fs::remove_file(&file);
        if let (Ok(terminal_id), Some(read)) = (TerminalPublicId::parse(stem), read) {
            handed.insert(terminal_id, read);
        }
    }
    handed
}

/// The handed bytes that continue a stream resuming at `resume` of
/// `generation`: `(start, bytes)` when they end exactly there.
pub(super) fn continuing(handed: Handed, generation: &str, resume: u64) -> Option<(u64, Vec<u8>)> {
    let (handed_generation, start, bytes) = handed;
    (!bytes.is_empty()
        && handed_generation == generation
        && start.checked_add(bytes.len() as u64) == Some(resume))
    .then_some((start, bytes))
}

#[cfg(test)]
#[path = "handoff_tests.rs"]
mod tests;
