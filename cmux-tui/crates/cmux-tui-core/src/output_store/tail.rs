//! Snapshot mode's tail journal: the output a terminal printed after its
//! last snapshot, so a kill of the daemon and every terminal host (REOPEN-F3)
//! loses only the last [`super::TAIL_FLUSH_INTERVAL`] of output, whether or
//! not the output stopped (and bytes that changed no stored content; see
//! `output_store.rs`).
//!
//! File: `<terminal id>.tail` = `CMUXTAIL1\n` + one JSON line (`generation`,
//! `start`: the stream offset of the snapshot it continues) + frames in the
//! segment format (`start offset (u64 LE) | compressed length (u32 LE) | raw
//! length (u32 LE) | gzip`). The writer appends one frame per changed
//! terminal per pass (write(2) only; the tails written since their last
//! sync are synced together every [`super::TAIL_SYNC_INTERVAL`], and each
//! at quit). A snapshot is the compaction: it records
//! its stream offset, and the tail file goes once the snapshot is in place.
//! A frame cut by a crash ends the read.
//!
//! Restore: the snapshot's replay, then the tail's bytes from exactly the
//! snapshot's offset (a gap or another generation: the snapshot alone),
//! written into a scratch terminal of the snapshot's size, replayed bounded.

use std::fs;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::codec::{
    gzip_compress_into, gzip_decompress_into_bounded, open_create_in_dir, read_exact_at_file,
    read_file_bounded,
};
use crate::resource::TerminalPublicId;
use crate::workspace_registry::terminal_respawn_store::TerminalReplay;

const MAGIC: &[u8] = b"CMUXTAIL1\n";
pub(super) const SUFFIX: &str = "tail";
const FRAME_HEADER_BYTES: usize = 16;
/// A tail file larger than this is not read back (corrupt or foreign).
const MAX_TAIL_FILE_BYTES: u64 = 64 * 1024 * 1024;
/// The largest raw frame a reader accepts.
const MAX_FRAME_RAW_BYTES: u32 = 64 * 1024 * 1024;
/// Maximum JSON header line length accepted in `header_extent`.
const MAX_HEADER_BYTES: usize = 4096;
/// `CAN` (aborts a control string) and a final Kitty chunk (ends a chunked
/// upload): what a restore writes when its screen ends inside an upload.
const UNFINISHED_UPLOAD_END: &[u8] = b"\x18\x1b_Gm=0;\x1b\\";

#[derive(Serialize)]
struct TailHeaderRef<'a> {
    generation: &'a str,
    start: u64,
}

#[derive(Deserialize)]
struct TailHeader {
    generation: String,
    start: u64,
}

pub(super) fn path(directory: &Path, terminal_id: &TerminalPublicId) -> PathBuf {
    directory.join(format!("{}.{SUFFIX}", terminal_id.as_str()))
}

/// Remove terminal `terminal_id`'s tail (a snapshot covers it, the terminal
/// is incognito, or its history was cleared).
pub(super) fn remove(directory: &Path, terminal_id: &TerminalPublicId) {
    let _ = fs::remove_file(path(directory, terminal_id));
}

/// Append `bytes` (stream offsets `start..`) to the tail that continues the
/// snapshot at `base` of `generation`; the file is created with its header
/// when absent. `sync`: fsync the file after the write (the quit pass).
pub(super) fn append(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    base: u64,
    start: u64,
    bytes: &[u8],
    sync: bool,
) -> anyhow::Result<()> {
    let target = path(directory, terminal_id);
    let mut file = open_create_in_dir(directory, || {
        fs::OpenOptions::new().create(true).append(true).open(&target)
    })?;
    let is_new = file.metadata()?.len() == 0;
    let raw_len = u32::try_from(bytes.len())?;

    let header_reserve =
        if is_new { MAGIC.len().saturating_add(generation.len()).saturating_add(64) } else { 0 };
    let mut payload = Vec::with_capacity(
        header_reserve
            .saturating_add(FRAME_HEADER_BYTES)
            .saturating_add(bytes.len().min(64 * 1024)),
    );
    if is_new {
        payload.extend_from_slice(MAGIC);
        serde_json::to_writer(&mut payload, &TailHeaderRef { generation, start: base })?;
        payload.push(b'\n');
    }

    let frame_pos = payload.len();
    payload.extend_from_slice(&[0_u8; FRAME_HEADER_BYTES]);
    let body_pos = payload.len();
    gzip_compress_into(bytes, &mut payload)?;
    let compressed_len = u32::try_from(payload.len().saturating_sub(body_pos))?;

    if let Some(hdr) = payload.get_mut(frame_pos..body_pos) {
        if let Some(s) = hdr.get_mut(0..8) {
            s.copy_from_slice(&start.to_le_bytes());
        }
        if let Some(c) = hdr.get_mut(8..12) {
            c.copy_from_slice(&compressed_len.to_le_bytes());
        }
        if let Some(r) = hdr.get_mut(12..16) {
            r.copy_from_slice(&raw_len.to_le_bytes());
        }
    }

    file.write_all(&payload)?;
    if sync {
        file.sync_data()?;
    }
    Ok(())
}

/// Fsync a tail written without one (the quit pass; F_FULLFSYNC on macOS).
pub(super) fn sync(directory: &Path, terminal_id: &TerminalPublicId) {
    if let Ok(file) = fs::File::open(path(directory, terminal_id)) {
        let _ = file.sync_data();
    }
}

/// The sync of a tail written without one while the daemon runs, every
/// [`super::TAIL_SYNC_INTERVAL`]; whether a file was synced. On macOS it is
/// F_BARRIERFSYNC, not the F_FULLFSYNC of [`sync`]: the file's bytes go to
/// the drive, in order before later writes, and the drive's cache is not
/// flushed (0.5 ms against 3.9 ms on a Mac mini,
/// `terminal_host_runtime/sys/unix/barrier_sync.rs`). A power loss can so
/// take back output the drive still held in its cache; terminal output is
/// not structure, and the registry's WAL runs the same way
/// (`workspace_registry/wal_durability.rs`). It falls back to the full sync
/// where the file system refuses the barrier; fdatasync elsewhere.
pub(super) fn sync_ordered(directory: &Path, terminal_id: &TerminalPublicId) -> bool {
    let Ok(file) = fs::File::open(path(directory, terminal_id)) else { return false };
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // SAFETY: fcntl on a descriptor this File owns, with no pointer
        // argument.
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_BARRIERFSYNC) } != -1 {
            return true;
        }
    }
    file.sync_data().is_ok()
}

/// One tail frame: its stream offset and raw bytes.
type Frame = (u64, Vec<u8>);

/// (generation, snapshot offset it continues, frames) of a tail file.
fn read_file(file: &Path) -> Option<(String, u64, Vec<Frame>)> {
    let contents = read_file_bounded(file, MAX_TAIL_FILE_BYTES)?;
    let rest = contents.strip_prefix(MAGIC)?;
    let newline = memchr::memchr(b'\n', rest)?;
    let header: TailHeader = serde_json::from_slice(rest.get(..newline)?).ok()?;
    let body = rest.get(newline.saturating_add(1)..)?;
    use crate::terminal_host_protocol::{wire_u32, wire_u64};
    let mut frames = Vec::new();
    let mut at = 0_usize;
    while body.len().saturating_sub(at) >= FRAME_HEADER_BYTES {
        let (Some(start), Some(compressed), Some(raw)) = (
            wire_u64(body, at),
            wire_u32(body, at.saturating_add(8)),
            wire_u32(body, at.saturating_add(12)),
        ) else {
            break;
        };
        let begin = at.saturating_add(FRAME_HEADER_BYTES);
        let Some(end) = begin.checked_add(compressed as usize).filter(|end| *end <= body.len())
        else {
            break;
        };
        if raw > MAX_FRAME_RAW_BYTES {
            break;
        }
        let raw_usize = usize::try_from(raw).ok()?;
        let mut bytes = Vec::with_capacity(raw_usize);
        let Some(frame) = body.get(begin..end) else { break };
        if !gzip_decompress_into_bounded(frame, raw_usize, &mut bytes) || bytes.len() != raw_usize {
            break;
        }
        frames.push((start, bytes));
        at = end;
    }
    Some((header.generation, header.start, frames))
}

/// The tail's bytes of `generation` from exactly stream offset `from`, in
/// order, up to the first gap. Empty when there is no such tail.
pub(super) fn bytes_after(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    from: u64,
) -> Vec<u8> {
    let Some((tail_generation, _, frames)) = read_file(&path(directory, terminal_id)) else {
        return Vec::new();
    };
    if tail_generation != generation {
        return Vec::new();
    }
    let mut cursor = from;
    let mut out = Vec::new();
    for (start, bytes) in frames {
        let end = start.saturating_add(bytes.len() as u64);
        if end <= cursor {
            continue;
        }
        if start > cursor {
            // A gap: nothing after it continues the restored stream.
            break;
        }
        let skip = usize::try_from(cursor.saturating_sub(start)).unwrap_or(usize::MAX);
        out.extend_from_slice(bytes.get(skip..).unwrap_or_default());
        cursor = end;
    }
    out
}

/// The stream end each tail recorded, by terminal: (generation, end), from
/// the frame headers (no decompression; read once at start).
pub(super) fn stream_ends(
    directory: &Path,
) -> std::collections::HashMap<TerminalPublicId, (String, u64)> {
    let Ok(entries) = fs::read_dir(directory) else { return Default::default() };
    entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            (path.extension()? == SUFFIX).then_some(())?;
            let terminal_id = TerminalPublicId::parse(path.file_stem()?.to_str()?).ok()?;
            let (generation, base, end) = header_extent(&path)?;
            Some((terminal_id, (generation, base.max(end))))
        })
        .collect()
}

/// Threshold below which reading a tail/segment file in one syscall beats repeated `pread64` jumps.
const INLINE_SCAN_MAX_BYTES: u64 = 64 * 1024;

/// (generation, snapshot offset, largest frame end) of a tail file from its
/// header and frame headers: single-syscall in-memory walk for small files (`<= 64 KiB`),
/// and stack-buffered header read + `pread64` jumps for large files (never reading
/// megabytes of compressed bodies into memory). A cut frame ends the walk.
fn header_extent(file: &Path) -> Option<(String, u64, u64)> {
    use crate::terminal_host_protocol::{wire_u32, wire_u64};
    let mut handle = fs::File::open(file).ok()?;
    let len = handle.metadata().ok()?.len();
    if len > MAX_TAIL_FILE_BYTES || len < MAGIC.len() as u64 {
        return None;
    }
    if len <= INLINE_SCAN_MAX_BYTES {
        let len_usize = usize::try_from(len).ok()?;
        let mut buf = vec![0_u8; len_usize];
        let mut filled = 0_usize;
        while filled < len_usize {
            let dst = buf.get_mut(filled..)?;
            let n = handle.read(dst).ok()?;
            if n == 0 {
                break;
            }
            filled = filled.saturating_add(n);
        }
        let contents = buf.get(..filled)?;
        let rest = contents.strip_prefix(MAGIC)?;
        let newline = memchr::memchr(b'\n', rest)?;
        let header: TailHeader = serde_json::from_slice(rest.get(..newline)?).ok()?;
        let body = rest.get(newline.saturating_add(1)..)?;
        let mut at = 0_usize;
        let mut end = header.start;
        while body.len().saturating_sub(at) >= FRAME_HEADER_BYTES {
            let (Some(start), Some(compressed), Some(raw)) = (
                wire_u64(body, at),
                wire_u32(body, at.saturating_add(8)),
                wire_u32(body, at.saturating_add(12)),
            ) else {
                break;
            };
            let Some(next) = at
                .saturating_add(FRAME_HEADER_BYTES)
                .checked_add(compressed as usize)
                .filter(|next| *next <= body.len())
            else {
                break;
            };
            if raw > MAX_FRAME_RAW_BYTES {
                break;
            }
            end = end.max(start.saturating_add(u64::from(raw)));
            at = next;
        }
        return Some((header.generation, header.start, end));
    }

    let mut head_buf = [0_u8; MAGIC.len() + MAX_HEADER_BYTES];
    let want = head_buf.len();
    let mut filled = 0_usize;
    while filled < want {
        let dst = head_buf.get_mut(filled..want)?;
        let n = handle.read(dst).ok()?;
        if n == 0 {
            break;
        }
        filled = filled.saturating_add(n);
        if filled >= MAGIC.len() {
            if head_buf.get(..MAGIC.len()) != Some(MAGIC) {
                return None;
            }
            if memchr::memchr(b'\n', head_buf.get(MAGIC.len()..filled)?).is_some() {
                break;
            }
        }
    }
    let rest = head_buf.get(..filled)?.strip_prefix(MAGIC)?;
    let newline = memchr::memchr(b'\n', rest)?;
    let header: TailHeader = serde_json::from_slice(rest.get(..newline)?).ok()?;
    let body_start = (MAGIC.len().saturating_add(newline).saturating_add(1)) as u64;

    let mut at = body_start;
    let mut end = header.start;
    let mut frame_hdr = [0_u8; FRAME_HEADER_BYTES];
    while len.saturating_sub(at) >= FRAME_HEADER_BYTES as u64 {
        let buf_end = filled as u64;
        let hdr_end = at.saturating_add(FRAME_HEADER_BYTES as u64);
        let hdr_slice = if hdr_end <= buf_end {
            let start_idx = usize::try_from(at).ok()?;
            let end_idx = usize::try_from(hdr_end).ok()?;
            head_buf.get(start_idx..end_idx)?
        } else {
            if read_exact_at_file(&handle, at, &mut frame_hdr).is_err() {
                break;
            }
            &frame_hdr
        };
        let (Some(start), Some(compressed), Some(raw)) =
            (wire_u64(hdr_slice, 0), wire_u32(hdr_slice, 8), wire_u32(hdr_slice, 12))
        else {
            break;
        };
        let Some(next) = hdr_end.checked_add(u64::from(compressed)).filter(|next| *next <= len)
        else {
            break;
        };
        if raw > MAX_FRAME_RAW_BYTES {
            break;
        }
        end = end.max(start.saturating_add(u64::from(raw)));
        at = next;
    }
    Some((header.generation, header.start, end))
}

/// The snapshot `snapshot` with `tail`, the tail bytes after its end
/// ([`bytes_after`]): the screen the terminal had at the end of its tail, as
/// a bounded replay that fits a respawn seed. The snapshot alone when no tail
/// continues it.
///
/// `scrollback` is the respawned terminal's own scrollback limit: the
/// scratch terminal keeps as much history as the terminal it seeds will, no
/// less (it was a fixed 10 MB, below a larger configured `scrollback`).
pub(super) fn restore(snapshot: TerminalReplay, tail: &[u8], scrollback: usize) -> TerminalReplay {
    if tail.is_empty() {
        return snapshot;
    }
    rebuild(&snapshot, tail, scrollback).unwrap_or(snapshot)
}

fn rebuild(snapshot: &TerminalReplay, tail: &[u8], scrollback: usize) -> Option<TerminalReplay> {
    let (cols, rows) = (snapshot.cols.max(1), snapshot.rows.max(1));
    let mut terminal =
        ghostty_vt::Terminal::new(cols, rows, scrollback, ghostty_vt::Callbacks::default()).ok()?;
    terminal.vt_write(&snapshot.bytes);
    terminal.vt_write(tail);
    let budget = crate::surface::SEED_REPLAY_MAX_BYTES;
    let replay = match terminal.vt_replay_bounded(budget) {
        Ok(replay) => replay,
        Err(_) => {
            // The tail ends inside an upload too large to replay (the lost
            // program never ended it): abort the control string and end the
            // upload; the screen's text stays, the half-sent image goes.
            terminal.vt_write(UNFINISHED_UPLOAD_END);
            terminal.vt_replay_bounded(budget).ok()?
        }
    };
    let bytes = replay.into_self_contained_bytes();
    Some(TerminalReplay { cols, rows, bytes })
}

#[cfg(test)]
#[path = "tail_tests.rs"]
mod tests;
