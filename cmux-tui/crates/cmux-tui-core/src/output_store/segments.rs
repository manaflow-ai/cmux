//! Full-mode segment files: every output byte a terminal printed, outside
//! the journal, in append-only compressed files per terminal.
//!
//! `<store>/<terminal id>/<generation key>-<first offset>.seg` holds frames:
//! `start offset (u64 LE) | compressed length (u32 LE) | raw length (u32 LE)
//! | gzip`. The writer appends one frame per terminal per flush (every few
//! seconds and at quit, never an fsync per write) and starts a new file past
//! [`SEGMENT_FILE_BYTES`]. A frame cut by a crash is ignored when read. A
//! newest file that cannot be checked is left as it is; when it holds the
//! new file's name, the new one is `<key>-<first offset>-<n>.seg`.
//!
//! A flush whose terminal content did not change since the previous stored
//! frame (the same digest the snapshot writer uses: a cursor redraw or a
//! repaint of the same frame) keeps its bytes in memory, up to
//! [`UNCHANGED_FLUSH_BYTES`], and writes them with the next change or at
//! quit. The files hold every byte in order, and an idle terminal writes
//! almost nothing.
//!
//! A frame that cannot be written stays in memory and is retried on the next
//! pass, up to [`MAX_UNWRITTEN_BYTES`] per terminal; past it the oldest
//! unwritten bytes are dropped and a read reports the gap.
//!
//! Caps: per terminal (`terminal.persistence.maxBytesPerTerminal`, default
//! 100 MB) and in total (`terminal.persistence.maxTotalBytes`, default
//! 2 GB). Past a cap the oldest files go first.

use cmux_tui_util::sort::SliceSortErased as _;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, PoisonError};

use super::codec::{
    encode_hex_8, gzip_compress_into, gzip_decompress_into_bounded, hex_8_string,
    open_create_in_dir, read_exact_at_file,
};
use super::{OutputWindow, PersistencePolicy, TerminalLog};
use crate::resource::TerminalPublicId;

const SUFFIX: &str = "seg";
/// A segment file is closed and a new one started past this size.
const SEGMENT_FILE_BYTES: u64 = 8 * 1024 * 1024;
const FRAME_HEADER_BYTES: usize = 16;
/// The most raw bytes one flush writes as one frame: the threshold at which
/// output wakes the writer at once, well under what a reader accepts.
const MAX_FLUSH_FRAME_BYTES: usize = super::FULL_PENDING_WAKE_BYTES;
/// Unchanged-content bytes a terminal holds before they are written anyway.
const UNCHANGED_FLUSH_BYTES: usize = 1024 * 1024;
/// The largest raw frame a reader accepts (a flush is at most a few MB).
const MAX_FRAME_RAW_BYTES: u32 = 64 * 1024 * 1024;
/// Bytes a terminal keeps in memory while its segment writes fail: the
/// newest are kept for the retry, older ones are dropped (a reported gap).
const MAX_UNWRITTEN_BYTES: usize = 8 * 1024 * 1024;

struct VerifiedSegment {
    path: PathBuf,
    generation: Box<str>,
    len: u64,
}

/// Whether full mode collects bytes (set by the writer from the policy).
#[derive(Default)]
pub(crate) struct Segments {
    enabled: AtomicBool,
    /// Active segment file this daemon last appended to, keyed O(1) by
    /// `terminal_directory`: avoids `read_dir` + `create_dir_all` + `statx`
    /// on steady-state appends and makes `forget` O(1).
    verified: std::sync::Mutex<std::collections::HashMap<PathBuf, VerifiedSegment>>,
}

impl Segments {
    pub(crate) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    pub(crate) fn set_enabled(&self, enabled: bool) {
        self.enabled.store(enabled, Ordering::Relaxed);
    }

    /// Forgets what this daemon knows of a terminal's segment files; call
    /// when they are removed.
    pub(crate) fn forget(&self, directory: &Path, terminal_id: &TerminalPublicId) {
        let terminal_directory = terminal_directory(directory, terminal_id);
        self.verified.lock().unwrap_or_else(PoisonError::into_inner).remove(&terminal_directory);
    }

    /// Forgets every terminal's segment files (all were removed).
    pub(crate) fn forget_all(&self) {
        self.verified.lock().unwrap_or_else(PoisonError::into_inner).clear();
    }
}

fn generation_key_bytes(generation: &str) -> [u8; 16] {
    // A stable digest (std's hasher may change between Rust releases, and
    // file names must outlive a daemon upgrade).
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(generation.as_bytes());
    let mut head = [0_u8; 8];
    if let Some(first8) = digest.get(..8) {
        head.copy_from_slice(first8);
    }
    encode_hex_8(head)
}

fn legacy_generation_key_bytes(generation: &str) -> [u8; 16] {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    generation.hash(&mut hasher);
    encode_hex_8(hasher.finish().to_be_bytes())
}

fn generation_key(generation: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(generation.as_bytes());
    let mut head = [0_u8; 8];
    if let Some(first8) = digest.get(..8) {
        head.copy_from_slice(first8);
    }
    hex_8_string(head)
}

/// The key files were named with before the stable digest (std's hasher):
/// read only, so a daemon upgrade still finds the segments it stored.
fn legacy_generation_key(generation: &str) -> String {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    generation.hash(&mut hasher);
    hex_8_string(hasher.finish().to_be_bytes())
}

fn terminal_directory(directory: &Path, terminal_id: &TerminalPublicId) -> PathBuf {
    directory.join(terminal_id.as_str())
}

/// A segment file name: `<key>-<first offset>.seg`, or
/// `<key>-<first offset>-<n>.seg` for the n-th file started at the same
/// offset beside one that could not be used. Returns (key, first offset, n).
fn parse_file_name(path: &Path) -> Option<(&str, u64, u32)> {
    if path.extension()? != SUFFIX {
        return None;
    }
    let (key, rest) = path.file_stem()?.to_str()?.split_once('-')?;
    let (start, n) = match rest.split_once('-') {
        Some((start, n)) => (start, n.parse::<u32>().ok()?),
        None => (rest, 0),
    };
    Some((key, start.parse::<u64>().ok()?, n))
}

/// The segment files of one generation, oldest first: (first offset, path).
fn generation_files(terminal_directory: &Path, generation: &str) -> Vec<(u64, PathBuf)> {
    let cur_key = generation_key_bytes(generation);
    let leg_key = legacy_generation_key_bytes(generation);
    let Ok(entries) = fs::read_dir(terminal_directory) else { return Vec::new() };
    let mut files = entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            let (file_key, start, n) = parse_file_name(&path)?;
            let fk = file_key.as_bytes();
            (fk == cur_key.as_slice() || fk == leg_key.as_slice()).then_some(())?;
            Some(((start, n), path))
        })
        .collect::<Vec<_>>();
    files.sort();
    files.into_iter().map(|((start, _), path)| (start, path)).collect()
}

/// Files a frame may be started in beside unusable ones at its offset.
const MAX_SIBLING_FILES: u32 = 64;

/// A name for a new file whose first frame starts at `start` that no entry
/// of the folder has (an unusable file may hold the plain name).
fn new_file_path(terminal_directory: &Path, generation: &str, start: u64) -> Option<PathBuf> {
    let key = generation_key(generation);
    (0..MAX_SIBLING_FILES)
        .map(|n| {
            let name = if n == 0 {
                format!("{key}-{start:020}.{SUFFIX}")
            } else {
                format!("{key}-{start:020}-{n}.{SUFFIX}")
            };
            terminal_directory.join(name)
        })
        .find(|path| {
            fs::symlink_metadata(path)
                .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
        })
}

/// What a flush leaves for the caller to schedule.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct FlushOutcome {
    /// A write failed: those logs are dirty again, the next pass retries.
    pub(super) failed: bool,
    /// A log still holds a frame's worth of bytes after its frame (a
    /// flood): it is dirty again, and the next pass is due at once.
    pub(super) flooded: bool,
}

/// Append the pending bytes of each log as one frame of at most
/// [`MAX_FLUSH_FRAME_BYTES`] (content-changed logs only, `digests` from the
/// snapshot writer), then apply the caps.
pub(super) fn flush_logs(
    segments: &Segments,
    directory: &Path,
    logs: &[(Arc<TerminalLog>, Option<u64>)],
    policy: PersistencePolicy,
    quitting: bool,
) -> FlushOutcome {
    let mut wrote = false;
    let mut failed = false;
    let mut flooded = false;
    for (log, digest) in logs {
        let (generation, start, bytes) = {
            let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.pending.is_empty() {
                continue;
            }
            // Redraws of unchanged content (a blinking or moving cursor)
            // wait in memory until a change, quit or
            // [`UNCHANGED_FLUSH_BYTES`]: an idle terminal writes almost
            // nothing, and the files still hold every byte in order.
            let unchanged = digest.is_some() && *digest == state.segment_digest;
            if unchanged && !quitting && state.pending.len() < UNCHANGED_FLUSH_BYTES {
                continue;
            }
            // A copy: the bytes stay readable from memory until the frame
            // that holds them is in the file (a read never sees them in
            // neither place).
            // At most one frame's worth: a flood is written in frames a
            // reader accepts, back to back (the caller runs the next pass at
            // once), never as one frame of everything that came meanwhile.
            let take = state.pending.len().min(MAX_FLUSH_FRAME_BYTES);
            let bytes = state.pending.get(..take).unwrap_or_default().to_vec();
            // The digest names the screen after every pending byte: only a
            // flush of all of them may record it.
            state.segment_digest = if take == state.pending.len() { *digest } else { None };
            (state.generation.clone(), state.pending_start, bytes)
        };
        let terminal_directory = terminal_directory(directory, &log.terminal_id);
        let written = match append_frame(segments, &terminal_directory, &generation, start, &bytes)
        {
            Ok(()) => true,
            Err(error) => {
                eprintln!(
                    "cmux-tui: terminal {} output segment was not written: {error:#}",
                    log.terminal_id
                );
                false
            }
        };
        wrote |= written;
        let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        // A new generation, a mode change or a clear replaced the bytes
        // meanwhile: nothing here is ours to drop.
        let ours = state.generation == generation
            && state.pending_start == start
            && state.pending.len() >= bytes.len();
        if ours && written {
            // Only written bytes leave memory: every byte before
            // `unflushed_start` is in a segment file (read_after relies on it).
            state.pending.drain(..bytes.len());
            state.pending_start = start.saturating_add(bytes.len() as u64);
            if state.pending.len() >= MAX_FLUSH_FRAME_BYTES {
                state.dirty = true;
                flooded = true;
            }
        } else if ours {
            // Not written (a full disk, an IO error): the next pass tries
            // again, changed content or not. Memory stays bounded on
            // purpose (a busy terminal on a full disk must not grow the
            // daemon without limit): past MAX_UNWRITTEN_BYTES the oldest
            // unwritten bytes go, and a read reports the gap (the window
            // ends truncated and the next one starts after it).
            state.segment_digest = None;
            state.dirty = true;
            failed = true;
            let excess = state.pending.len().saturating_sub(MAX_UNWRITTEN_BYTES);
            if excess > 0 {
                state.pending.drain(..excess);
                state.pending_start = state.pending_start.saturating_add(excess as u64);
                eprintln!(
                    "cmux-tui: terminal {} dropped {excess} output bytes that could not be stored",
                    log.terminal_id
                );
            }
        }
        drop(state);
        enforce_terminal_cap(&terminal_directory, policy.max_bytes_per_terminal);
    }
    if wrote {
        enforce_total_cap(directory, policy.max_total_bytes);
    }
    FlushOutcome { failed, flooded }
}

fn encode_frame(start: u64, bytes: &[u8]) -> anyhow::Result<Vec<u8>> {
    let raw_len = u32::try_from(bytes.len())?;
    let mut frame = Vec::with_capacity(
        FRAME_HEADER_BYTES.saturating_add(bytes.len().min(64 * 1024)),
    );
    frame.extend_from_slice(&[0_u8; FRAME_HEADER_BYTES]);
    gzip_compress_into(bytes, &mut frame)?;
    let compressed_len = u32::try_from(frame.len().saturating_sub(FRAME_HEADER_BYTES))?;
    if let Some(hdr) = frame.get_mut(..FRAME_HEADER_BYTES) {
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
    Ok(frame)
}

fn append_frame(
    segments: &Segments,
    terminal_directory: &Path,
    generation: &str,
    start: u64,
    bytes: &[u8],
) -> anyhow::Result<()> {
    let frame = encode_frame(start, bytes)?;
    let frame_len = frame.len() as u64;
    let mut verified = segments.verified.lock().unwrap_or_else(PoisonError::into_inner);

    // Steady-state fast path: reuse the verified active segment file without
    // `create_dir_all`, `read_dir`, or a separate pre-open `statx`.
    if let Some(entry) = verified.get_mut(terminal_directory)
        && entry.generation.as_ref() == generation
        && entry.len < SEGMENT_FILE_BYTES
        && let Ok(mut handle) = fs::OpenOptions::new().append(true).open(&entry.path)
        && handle.metadata().is_ok_and(|meta| meta.len() == entry.len)
    {
        handle.write_all(&frame)?;
        entry.len = entry.len.saturating_add(frame_len);
        return Ok(());
    }

    // Cold/fallback path: scan existing files (creating the terminal dir only
    // if missing), check/truncate cut tails, or start a new segment file.
    let newest = generation_files(terminal_directory, generation).pop();
    let reusable = newest.and_then(|(_, path)| {
        let len = fs::metadata(&path).ok()?.len();
        if len >= SEGMENT_FILE_BYTES {
            return None;
        }
        let whole = if verified
            .get(terminal_directory)
            .is_some_and(|v| v.path == path && v.len == len)
        {
            len
        } else {
            whole_decodable_frames(&path)?
        };
        Some((path, len, whole))
    });
    let (file, base_len) = match reusable {
        Some((path, len, whole)) => {
            if whole < len {
                fs::OpenOptions::new().write(true).open(&path)?.set_len(whole)?;
            }
            (path, whole)
        }
        None => {
            let path = new_file_path(terminal_directory, generation, start)
                .ok_or_else(|| anyhow::anyhow!("no free segment file name at offset {start}"))?;
            (path, 0)
        }
    };
    let mut handle = open_create_in_dir(terminal_directory, || {
        fs::OpenOptions::new().create(true).append(true).open(&file)
    })?;
    handle.write_all(&frame)?;
    let new_len = base_len.saturating_add(frame_len);
    verified.insert(
        terminal_directory.to_path_buf(),
        VerifiedSegment { path: file, generation: Box::from(generation), len: new_len },
    );
    Ok(())
}

/// Frames of a segment file in order: (start offset, raw bytes). Stops at a
/// cut or corrupt frame.
fn frames(path: &Path) -> Vec<(u64, Vec<u8>)> {
    let Ok(contents) = fs::read(path) else { return Vec::new() };
    let mut out = Vec::new();
    let mut at = 0_usize;
    use crate::terminal_host_protocol::{wire_u32, wire_u64};
    while contents.len().saturating_sub(at) >= FRAME_HEADER_BYTES {
        let (Some(start), Some(compressed), Some(raw)) = (
            wire_u64(&contents, at),
            wire_u32(&contents, at.saturating_add(8)),
            wire_u32(&contents, at.saturating_add(12)),
        ) else {
            break;
        };
        let body = at.saturating_add(FRAME_HEADER_BYTES);
        let Some(end) = body.checked_add(compressed as usize).filter(|end| *end <= contents.len())
        else {
            break;
        };
        if raw > MAX_FRAME_RAW_BYTES {
            break;
        }
        let Ok(raw_usize) = usize::try_from(raw) else { break };
        let mut bytes = Vec::with_capacity(raw_usize);
        let Some(frame) = contents.get(body..end) else { break };
        if !gzip_decompress_into_bounded(frame, raw_usize, &mut bytes) || bytes.len() != raw_usize {
            break;
        }
        out.push((start, bytes));
        at = end;
    }
    out
}

/// Stored output of `generation` at or after `after`, at most `budget`
/// bytes. `None` when nothing stored reaches past `after`.
///
/// Every file of the generation takes part, not only those named at or
/// after the cursor: a file named earlier can hold bytes after it (an older
/// daemon resumed behind, so files overlap). Frames are taken in stream
/// order from their headers, and only the frames the window needs are
/// decompressed. A cursor in a range no file holds starts at the next stored
/// byte (`start_offset` says where), as a memory read starts at the oldest
/// kept byte; a gap after the window's first byte ends the window as
/// truncated, and the next read starts after it.
pub(super) fn read_after(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    after: u64,
    budget: usize,
) -> Option<OutputWindow> {
    let files = generation_files(&terminal_directory(directory, terminal_id), generation);
    // (header, file index, place in its file) of every frame past the cursor.
    let mut headers = Vec::new();
    // Keep already-open handles from header scanning so frame reads avoid a second open+close.
    let mut open: Vec<Option<fs::File>> = Vec::with_capacity(files.len());
    for (index, (_, path)) in files.iter().enumerate() {
        let Some((frames, _, file)) = frame_headers_with_file(path) else {
            open.push(None);
            continue;
        };
        let mut kept_any = false;
        for (place, header) in frames.into_iter().enumerate() {
            if header.end > after {
                headers.push((header, index, place));
                kept_any = true;
            }
        }
        open.push(kept_any.then_some(file));
    }
    headers.sort_by_key_erased(|(header, index, place)| (header.start, *index, *place));
    let mut broken: Vec<Option<usize>> = vec![None; files.len()];
    let mut compressed_buf = Vec::new();
    let mut decoded_buf = Vec::new();
    let mut window: Option<OutputWindow> = None;
    // The end of the stored bytes no frame could give (a body that does not
    // decode, and the frames after it in its file).
    let mut lost = 0_u64;
    for (header, index, place) in headers {
        if broken.get(index).copied().flatten().is_some_and(|at| place >= at) {
            lost = lost.max(header.end);
            continue;
        }
        if let Some(window) = window.as_mut() {
            if header.end <= window.next_offset {
                // Already in the window (an overlapping older frame).
                continue;
            }
            if header.start > window.next_offset {
                // A gap (bytes lost in a crash or pruned): no later frame
                // starts earlier, so the window ends before it, and the next
                // read starts after it.
                window.truncated = true;
                break;
            }
        }
        let decoded_ok = files
            .get(index)
            .zip(open.get_mut(index))
            .is_some_and(|((_, path), handle)| {
                read_frame_into(path, handle, &header, &mut compressed_buf, &mut decoded_buf)
            });
        if !decoded_ok {
            if let Some(at) = broken.get_mut(index) {
                *at = Some(place);
            }
            lost = lost.max(header.end);
            continue;
        }
        let start = header.start;
        let window = window.get_or_insert_with(|| OutputWindow {
            start_offset: start.max(after),
            next_offset: start.max(after),
            bytes: Vec::new(),
            truncated: false,
        });
        let room = budget.saturating_sub(window.bytes.len());
        if room == 0 {
            window.truncated = true;
            break;
        }
        // Bytes before the window's end (or the cursor) are skipped.
        let skip = usize::try_from(window.next_offset.saturating_sub(start)).unwrap_or(usize::MAX);
        let piece = decoded_buf.get(skip..).unwrap_or_default();
        let take = piece.len().min(room);
        window.bytes.extend_from_slice(piece.get(..take).unwrap_or(piece));
        let advance = skip.min(decoded_buf.len()).saturating_add(take);
        window.next_offset = start.saturating_add(advance as u64);
        if take < piece.len() {
            window.truncated = true;
            break;
        }
    }
    // Stored bytes after the window that no other file gave: the read is
    // not complete (a later read may find them once rewritten, or not).
    if let Some(window) = window.as_mut()
        && lost > window.next_offset
    {
        window.truncated = true;
    }
    window
}

/// One frame's header and where its body sits in the file.
struct FrameHeader {
    start: u64,
    /// `start` plus the raw length.
    end: u64,
    raw: u32,
    body: u64,
    compressed: u64,
}

/// Threshold below which scanning frame headers from a single `pread64` beats per-frame jumps.
const INLINE_HEADER_SCAN_MAX_BYTES: u64 = 64 * 1024;

/// The frames of a segment file read from their headers only (single read for small files
/// `<= 64 KiB`, `pread64` jumps for larger files, no decompression), in file order, the bytes
/// of whole frames, and the open file handle.
fn frame_headers_with_file(path: &Path) -> Option<(Vec<FrameHeader>, u64, fs::File)> {
    use crate::terminal_host_protocol::{wire_u32, wire_u64};
    let file = fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let mut frames = Vec::new();
    if len <= INLINE_HEADER_SCAN_MAX_BYTES {
        let len_usize = usize::try_from(len).ok()?;
        let mut buf = vec![0_u8; len_usize];
        if len_usize > 0 {
            read_exact_at_file(&file, 0, &mut buf).ok()?;
        }
        let mut at = 0_usize;
        while buf.len().saturating_sub(at) >= FRAME_HEADER_BYTES {
            let start = wire_u64(&buf, at)?;
            let compressed_u32 = wire_u32(&buf, at.saturating_add(8))?;
            let raw = wire_u32(&buf, at.saturating_add(12))?;
            let body = at.saturating_add(FRAME_HEADER_BYTES);
            let Some(next) = body.checked_add(compressed_u32 as usize) else { break };
            if next > buf.len() || raw > MAX_FRAME_RAW_BYTES {
                break;
            }
            let end = start.checked_add(u64::from(raw))?;
            frames.push(FrameHeader {
                start,
                end,
                raw,
                body: body as u64,
                compressed: u64::from(compressed_u32),
            });
            at = next;
        }
        return Some((frames, at as u64, file));
    }
    let mut at = 0_u64;
    let mut header = [0_u8; FRAME_HEADER_BYTES];
    while len.saturating_sub(at) >= FRAME_HEADER_BYTES as u64 {
        read_exact_at_file(&file, at, &mut header).ok()?;
        let start = wire_u64(&header, 0)?;
        let compressed = u64::from(wire_u32(&header, 8)?);
        let raw = wire_u32(&header, 12)?;
        let body = at.saturating_add(FRAME_HEADER_BYTES as u64);
        let Some(next) = body.checked_add(compressed) else { break };
        if next > len || raw > MAX_FRAME_RAW_BYTES {
            break;
        }
        let end = start.checked_add(u64::from(raw))?;
        frames.push(FrameHeader { start, end, raw, body, compressed });
        at = next;
    }
    Some((frames, at, file))
}

#[cfg(test)]
fn frame_headers(path: &Path) -> Option<(Vec<FrameHeader>, u64)> {
    let (frames, whole, _) = frame_headers_with_file(path)?;
    Some((frames, whole))
}

/// Reads and decompresses one frame into caller-owned reusable buffers (`pread64`).
fn read_frame_into(
    path: &Path,
    handle: &mut Option<fs::File>,
    header: &FrameHeader,
    compressed_buf: &mut Vec<u8>,
    out_buf: &mut Vec<u8>,
) -> bool {
    if handle.is_none() {
        let Ok(file) = fs::File::open(path) else { return false };
        *handle = Some(file);
    }
    let Some(file) = handle.as_ref() else { return false };
    let Ok(comp_len) = usize::try_from(header.compressed) else { return false };
    let Ok(raw_len) = usize::try_from(header.raw) else { return false };
    compressed_buf.resize(comp_len, 0);
    if read_exact_at_file(file, header.body, compressed_buf).is_err() {
        return false;
    }
    gzip_decompress_into_bounded(compressed_buf, raw_len, out_buf) && out_buf.len() == raw_len
}

/// The bytes of whole frames of a segment file when every whole frame
/// decodes to its raw length (a cut frame at the end is not counted), else
/// `None`: frames appended after an undecodable one would be unreadable.
fn whole_decodable_frames(path: &Path) -> Option<u64> {
    let (frames, whole, file) = frame_headers_with_file(path)?;
    let mut handle = Some(file);
    let mut compressed_buf = Vec::new();
    let mut decoded_buf = Vec::new();
    frames
        .iter()
        .all(|header| read_frame_into(path, &mut handle, header, &mut compressed_buf, &mut decoded_buf))
        .then_some(whole)
}

/// (bytes of whole frames, offset after the last frame) of a segment file,
/// from its frame headers.
fn frame_extent(path: &Path, file_start: u64) -> Option<(u64, u64)> {
    let (frames, whole, _) = frame_headers_with_file(path)?;
    Some((whole, frames.iter().map(|frame| frame.end).fold(file_start, u64::max)))
}

/// The stored stream end of every terminal and generation key (frame
/// headers only): read once at start.
pub(super) fn all_stream_ends(
    directory: &Path,
) -> std::collections::HashMap<(TerminalPublicId, String), u64> {
    let mut ends = std::collections::HashMap::new();
    let Ok(entries) = fs::read_dir(directory) else { return ends };
    for entry in entries.flatten() {
        let path = entry.path();
        let is_dir = entry.file_type().map_or_else(|_| path.is_dir(), |ft| ft.is_dir());
        let Some(terminal_id) = is_dir
            .then(|| path.file_name()?.to_str().and_then(|name| TerminalPublicId::parse(name).ok()))
            .flatten()
        else {
            continue;
        };
        let Ok(files) = fs::read_dir(&path) else { continue };
        // The end is the largest frame end in any of the key's files (frame
        // headers only): the file that starts last need not end last.
        let mut key_ends = std::collections::HashMap::<String, u64>::new();
        for file in files.flatten().map(|file| file.path()) {
            let Some((key, start, _)) = parse_file_name(&file) else { continue };
            let end = frame_extent(&file, start).map_or(start, |(_, end)| end);
            let known = key_ends.entry(key.to_owned()).or_insert(end);
            *known = (*known).max(end);
        }
        for (key, end) in key_ends {
            ends.insert((terminal_id.clone(), key), end);
        }
    }
    ends
}

/// Every key a generation's files may be named with (current, legacy).
pub(super) fn keys_of(generation: &str) -> [String; 2] {
    [generation_key(generation), legacy_generation_key(generation)]
}

/// Raw bytes a rebuild replays at most (the newest frames).
const REBUILD_MAX_RAW_BYTES: usize = 64 * 1024 * 1024;
/// The terminal of `generation` rebuilt from its stored frames (the newest
/// [`REBUILD_MAX_RAW_BYTES`]) as a VT replay that fits a respawn seed, in a
/// scratch terminal with the respawned terminal's own `scrollback` limit.
pub(super) fn rebuild(
    directory: &Path,
    terminal_id: &TerminalPublicId,
    generation: &str,
    cols: u16,
    rows: u16,
    scrollback: usize,
) -> Option<crate::workspace_registry::terminal_respawn_store::TerminalReplay> {
    let files = generation_files(&terminal_directory(directory, terminal_id), generation);
    let mut newest = Vec::new();
    let mut total = 0_usize;
    'files: for (_, path) in files.iter().rev() {
        for (_, bytes) in frames(path).into_iter().rev() {
            total = total.saturating_add(bytes.len());
            newest.push(bytes);
            if total >= REBUILD_MAX_RAW_BYTES {
                break 'files;
            }
        }
    }
    if newest.is_empty() {
        return None;
    }
    let mut terminal = ghostty_vt::Terminal::new(
        cols.max(1),
        rows.max(1),
        scrollback,
        ghostty_vt::Callbacks::default(),
    )
    .ok()?;
    for bytes in newest.iter().rev() {
        terminal.vt_write(bytes);
    }
    let budget = crate::surface::SEED_REPLAY_MAX_BYTES;
    let bytes = terminal.vt_replay_bounded(budget).ok()?.into_self_contained_bytes();
    Some(crate::workspace_registry::terminal_respawn_store::TerminalReplay { cols, rows, bytes })
}

fn segment_files(directory: &Path) -> Vec<(std::time::SystemTime, u64, PathBuf)> {
    let Ok(entries) = fs::read_dir(directory) else { return Vec::new() };
    entries
        .flatten()
        .filter(|entry| entry.path().extension().is_some_and(|extension| extension == SUFFIX))
        .filter_map(|entry| {
            let metadata = entry.metadata().ok()?;
            Some((metadata.modified().ok()?, metadata.len(), entry.path()))
        })
        .collect()
}

fn delete_oldest(mut files: Vec<(std::time::SystemTime, u64, PathBuf)>, cap: u64) {
    let mut total = files.iter().map(|(_, len, _)| len).sum::<u64>();
    if total <= cap {
        return;
    }
    files.sort();
    for (_, len, path) in files {
        if total <= cap {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

fn enforce_terminal_cap(terminal_directory: &Path, cap: u64) {
    delete_oldest(segment_files(terminal_directory), cap);
}

fn enforce_total_cap(directory: &Path, cap: u64) {
    let Ok(entries) = fs::read_dir(directory) else { return };
    let files = entries
        .flatten()
        .filter(|entry| entry.file_type().map_or_else(|_| entry.path().is_dir(), |ft| ft.is_dir()))
        .flat_map(|entry| segment_files(&entry.path()))
        .collect::<Vec<_>>();
    delete_oldest(files, cap);
}

/// Remove one terminal's segments.
pub(super) fn remove(directory: &Path, terminal_id: &TerminalPublicId) {
    let _ = fs::remove_dir_all(terminal_directory(directory, terminal_id));
}

/// Remove every terminal's segments (the mode is no longer `full`).
pub(super) fn remove_all(directory: &Path) {
    let Ok(entries) = fs::read_dir(directory) else { return };
    for entry in entries.flatten() {
        let is_dir = entry.file_type().map_or_else(|_| entry.path().is_dir(), |ft| ft.is_dir());
        if is_dir {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}

#[cfg(test)]
#[path = "segments_tests.rs"]
mod tests;
