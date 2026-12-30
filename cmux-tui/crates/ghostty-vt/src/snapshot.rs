//! GHOSTSNP terminal snapshots from the libghostty-vt snapshot encoder
//! (`include/ghostty/vt/snapshot.h`).
//!
//! A snapshot is a 10-byte envelope (`"GHOSTSNP"` + `u16` version) followed
//! by CRC32C-protected records: TERMINAL, per-screen SCREEN + PAGE records,
//! CONTINUATION, READY, then per-screen HISTORY + PAGE records (newest first)
//! and FINISH. The READY prefix is enough to render and resume the terminal;
//! history follows it.
//!
//! libghostty-vt encodes the complete snapshot only. The READY phase stops the
//! encoder from its writer callback as soon as the READY record is complete,
//! so a READY snapshot costs the active screens, not the scrollback.

use std::ffi::c_void;
use std::sync::OnceLock;

use crate::terminal::Terminal;
use crate::{Error, Result, check, sys};

/// Bytes in the envelope: 8-byte magic plus the `u16` format version.
pub const SNAPSHOT_ENVELOPE_LEN: usize = 10;
/// Bytes in a record header: `u16` tag, `u32` payload length, `u32` CRC32C.
pub const SNAPSHOT_RECORD_HEADER_LEN: usize = 10;
const SNAPSHOT_MAGIC: &[u8; 8] = b"GHOSTSNP";

/// Record tags of snapshot format version 1 (`src/terminal/snapshot/record.zig`).
pub mod tag {
    pub const TERMINAL: u16 = 1;
    pub const SCREEN: u16 = 2;
    pub const PAGE: u16 = 3;
    pub const HISTORY: u16 = 4;
    pub const READY: u16 = 5;
    pub const FINISH: u16 = 6;
    pub const CONTINUATION: u16 = 7;
    /// One screen's Kitty images and placements, before READY (ghostty-next
    /// `kitty.zig`, upstream c7f68a7f4). Optional.
    pub const KITTY_IMAGE_STORAGE: u16 = 8;
    /// The pixels of one Kitty image or animation frame, after READY.
    /// Optional.
    pub const KITTY_IMAGE_PAYLOAD: u16 = 9;
    /// The Kitty placements pinned to one history page, after its PAGE.
    /// Optional.
    pub const KITTY_IMAGE_PAGE_PLACEMENTS: u16 = 10;
    /// The prompt clear a resize put off until the shell's next byte
    /// (ghostty-next `prompt_redraw.zig`). Optional.
    pub const PROMPT_REDRAW: u16 = 11;
}

/// Which part of a snapshot to encode. Matches the surface-side phases of
/// ghostty-next (`GHOSTTY_SURFACE_SNAPSHOT_READY = 0`, `COMPLETE = 2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SnapshotPhase {
    /// Envelope through the READY record.
    Ready,
    /// The complete snapshot through FINISH.
    Complete,
}

/// One record inside an encoded snapshot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SnapshotRecord<'a> {
    pub tag: u16,
    /// Header and payload, exactly as encoded (CRC intact).
    pub bytes: &'a [u8],
}

impl SnapshotRecord<'_> {
    pub fn payload(&self) -> &[u8] {
        self.bytes.get(SNAPSHOT_RECORD_HEADER_LEN..).unwrap_or_default()
    }
}

/// Iterate the records of a snapshot (after the envelope). Stops at the first
/// incomplete record, so a READY prefix iterates through READY.
pub fn snapshot_records(snapshot: &[u8]) -> impl Iterator<Item = SnapshotRecord<'_>> {
    let mut at = if snapshot.len() >= SNAPSHOT_ENVELOPE_LEN { SNAPSHOT_ENVELOPE_LEN } else { 0 };
    let valid = snapshot.len() >= SNAPSHOT_ENVELOPE_LEN
        && snapshot.get(..8) == Some(SNAPSHOT_MAGIC.as_slice());
    std::iter::from_fn(move || {
        if !valid {
            return None;
        }
        let (tag, end) = record_header_and_end(snapshot, at)?;
        let bytes = snapshot.get(at..end)?;
        at = end;
        Some(SnapshotRecord { tag, bytes })
    })
}

fn record_header_and_end(bytes: &[u8], at: usize) -> Option<(u16, usize)> {
    let header = bytes.get(at..at.checked_add(SNAPSHOT_RECORD_HEADER_LEN)?)?;
    let &[t0, t1, l0, l1, l2, l3, ..] = header else {
        return None;
    };
    let tag = u16::from_le_bytes([t0, t1]);
    let payload_len = usize::try_from(u32::from_le_bytes([l0, l1, l2, l3])).ok()?;
    let end = at.checked_add(SNAPSHOT_RECORD_HEADER_LEN)?.checked_add(payload_len)?;
    (end <= bytes.len()).then_some((tag, end))
}

/// The format version in a snapshot envelope.
pub fn snapshot_envelope_version(snapshot: &[u8]) -> Option<u16> {
    let envelope = snapshot.get(..SNAPSHOT_ENVELOPE_LEN)?;
    let (magic, version) = envelope.split_at_checked(8)?;
    if magic != SNAPSHOT_MAGIC.as_slice() {
        return None;
    }
    let &[v0, v1] = version else {
        return None;
    };
    Some(u16::from_le_bytes([v0, v1]))
}

/// Byte length of the READY prefix of a snapshot (envelope through READY).
pub fn snapshot_ready_len(snapshot: &[u8]) -> Option<usize> {
    let mut end = SNAPSHOT_ENVELOPE_LEN;
    for record in snapshot_records(snapshot) {
        end = end.saturating_add(record.bytes.len());
        if record.tag == tag::READY {
            return Some(end);
        }
    }
    None
}

/// The bytes the idle digest hashes: for each SCREEN, PAGE and CONTINUATION
/// record of a READY prefix, in order, its `u16` tag, `u32` payload length
/// and payload, with the SCREEN history extent (payload bytes 4..12) zeroed.
/// A viewer that restored READY (with or without history pages, with any
/// scrollback budget) reproduces these bytes when its screens match the
/// host's. The TERMINAL record is excluded: it carries per-device values
/// (scrollback limits, cell pixel size).
pub fn snapshot_digest_input(ready: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(ready.len());
    for record in snapshot_records(ready) {
        if !matches!(record.tag, tag::SCREEN | tag::PAGE | tag::CONTINUATION) {
            continue;
        }
        let payload = record.payload();
        out.extend_from_slice(&record.tag.to_le_bytes());
        let payload_len = u32::try_from(payload.len()).unwrap_or(u32::MAX);
        out.extend_from_slice(&payload_len.to_le_bytes());
        let start = out.len();
        out.extend_from_slice(payload);
        if record.tag == tag::SCREEN
            && let Some(extent) = out.get_mut(start.saturating_add(4)..start.saturating_add(12))
        {
            extent.fill(0);
        }
    }
    out
}

/// The GHOSTSNP version this libghostty-vt writes. Read once from the
/// envelope of a 1x1 terminal's snapshot (the C API has no version getter).
pub fn snapshot_version() -> u16 {
    static VERSION: OnceLock<u16> = OnceLock::new();
    *VERSION.get_or_init(|| {
        let mut raw: sys::GhosttyTerminal = std::ptr::null_mut();
        if check(unsafe { sys::ghostty_terminal_new(std::ptr::null(), &mut raw, 1, 1) }).is_err() {
            return 0;
        }
        let bytes = encode_raw(raw, SnapshotPhase::Ready);
        unsafe { sys::ghostty_terminal_free(raw) };
        bytes.ok().and_then(|bytes| snapshot_envelope_version(&bytes)).unwrap_or(0)
    })
}

struct SnapshotSink {
    bytes: Vec<u8>,
    stop_after_ready: bool,
    scanned: usize,
    ready_end: Option<usize>,
}

impl SnapshotSink {
    fn advance(&mut self) {
        if self.scanned == 0 {
            if self.bytes.len() < SNAPSHOT_ENVELOPE_LEN {
                return;
            }
            self.scanned = SNAPSHOT_ENVELOPE_LEN;
        }
        while self.ready_end.is_none() {
            let Some((record_tag, end)) = record_header_and_end(&self.bytes, self.scanned) else {
                return;
            };
            if record_tag == tag::READY {
                self.ready_end = Some(end);
            }
            self.scanned = end;
        }
    }
}

unsafe extern "C" fn snapshot_sink_write(
    userdata: *mut c_void,
    data: *const u8,
    len: usize,
) -> bool {
    let sink = unsafe { &mut *(userdata as *mut SnapshotSink) };
    if len > 0 {
        sink.bytes.extend_from_slice(unsafe { std::slice::from_raw_parts(data, len) });
    }
    if !sink.stop_after_ready {
        return true;
    }
    sink.advance();
    // Returning false stops the encoder once READY is complete. The encoder
    // then reports GHOSTTY_IO_ERROR, which `encode_raw` treats as success.
    sink.ready_end.is_none()
}

fn encode_raw(raw: sys::GhosttyTerminal, phase: SnapshotPhase) -> Result<Vec<u8>> {
    let mut sink = SnapshotSink {
        bytes: Vec::new(),
        stop_after_ready: phase == SnapshotPhase::Ready,
        scanned: 0,
        ready_end: None,
    };
    let writer = sys::GhosttyWriter {
        write: Some(snapshot_sink_write),
        userdata: (&mut sink as *mut SnapshotSink).cast(),
    };
    let result = unsafe { sys::ghostty_snapshot_encode(raw, writer) };
    match phase {
        SnapshotPhase::Ready => {
            sink.advance();
            let Some(end) = sink.ready_end else {
                check(result)?;
                return Err(Error::InvalidValue);
            };
            sink.bytes.truncate(end);
            Ok(sink.bytes)
        }
        SnapshotPhase::Complete => {
            check(result)?;
            Ok(sink.bytes)
        }
    }
}

/// Restore a COMPLETE snapshot into a fresh terminal (the viewer side after
/// READY plus every HISTORY page) and encode that terminal's READY snapshot.
/// The result equals the source terminal's READY when the restore is
/// lossless. (A READY-only restore differs by design: its SCREEN records
/// declare the history extent the source had, while the restored terminal
/// holds no history until HISTORY pages arrive.)
pub fn reencode_ready(complete: &[u8]) -> Result<Vec<u8>> {
    encode_raw(DecodedTerminal::decode(complete)?.raw(), SnapshotPhase::Ready)
}

/// A terminal restored from a COMPLETE snapshot (with its unfinished escape
/// sequence retained), freed on drop. It has no callbacks; callers read it,
/// change an option on it, or (`alternate_replay`) write one mode reset to
/// it in the ground state, never program output.
pub(crate) struct DecodedTerminal(sys::GhosttyTerminal);

impl DecodedTerminal {
    pub(crate) fn decode(complete: &[u8]) -> Result<Self> {
        let mut decoder: sys::GhosttySnapshotDecoder = std::ptr::null_mut();
        check(unsafe {
            sys::ghostty_snapshot_decoder_new_buf(
                std::ptr::null(),
                &mut decoder,
                complete.as_ptr(),
                complete.len(),
            )
        })?;
        let retain = true;
        let mut restored: sys::GhosttyTerminal = std::ptr::null_mut();
        let result = check(unsafe {
            sys::ghostty_snapshot_decoder_set(
                decoder,
                sys::GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION,
                (&retain as *const bool).cast(),
            )
        })
        .and_then(|()| {
            check(unsafe { sys::ghostty_snapshot_decoder_decode(decoder, &mut restored) })
        });
        unsafe { sys::ghostty_snapshot_decoder_free(decoder) };
        // The decoder hands the terminal over only on success; free one it
        // left behind on a failure too (freeing null is a no-op).
        let decoded = Self(restored);
        result.map(|()| decoded)
    }

    pub(crate) fn raw(&self) -> sys::GhosttyTerminal {
        self.0
    }
}

impl Drop for DecodedTerminal {
    fn drop(&mut self) {
        unsafe { sys::ghostty_terminal_free(self.0) };
    }
}

/// One HISTORY page of the primary screen with the rows it covers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotHistoryPage {
    /// The PAGE record exactly as encoded (header, payload, CRC).
    pub record: Vec<u8>,
    /// Screen row (0 = oldest retained row) of the page's first row.
    pub first_row: u64,
    pub rows: u16,
}

/// Split the primary screen's HISTORY pages out of a complete snapshot,
/// newest first, with the screen rows each page covers. History pages cover
/// exactly the rows above the first SCREEN page, so the newest one ends at
/// the sum of all history page rows.
pub fn primary_history_pages(complete: &[u8]) -> Result<Vec<SnapshotHistoryPage>> {
    let mut records = snapshot_records(complete);
    let mut saw_ready = false;
    for record in records.by_ref() {
        if record.tag == tag::READY {
            saw_ready = true;
            break;
        }
    }
    if !saw_ready {
        return Err(Error::InvalidValue);
    }
    // The primary screen's HISTORY record comes first (TERMINAL declares the
    // primary screen first); stop at the next HISTORY or FINISH.
    let Some(history) = records.next() else { return Err(Error::InvalidValue) };
    let payload = history.payload();
    if history.tag != tag::HISTORY {
        return Err(Error::InvalidValue);
    }
    let &[_, _, c0, c1, c2, c3, ..] = payload else {
        return Err(Error::InvalidValue);
    };
    let page_count =
        usize::try_from(u32::from_le_bytes([c0, c1, c2, c3])).map_err(|_| Error::InvalidValue)?;
    let mut pages: Vec<(Vec<u8>, u16)> = Vec::with_capacity(page_count.min(4096));
    for _ in 0..page_count {
        let Some(page) = records.next() else { return Err(Error::InvalidValue) };
        let &[_, _, r0, r1, ..] = page.payload() else {
            return Err(Error::InvalidValue);
        };
        if page.tag != tag::PAGE {
            return Err(Error::InvalidValue);
        }
        let rows = u16::from_le_bytes([r0, r1]);
        pages.push((page.bytes.to_vec(), rows));
    }
    let total: u64 = pages.iter().map(|(_, rows)| u64::from(*rows)).sum();
    let mut bottom = total;
    Ok(pages
        .into_iter()
        .map(|(record, rows)| {
            bottom = bottom.saturating_sub(u64::from(rows));
            SnapshotHistoryPage { record, first_row: bottom, rows }
        })
        .collect())
}

impl Terminal {
    /// Encode a GHOSTSNP snapshot of this terminal. The caller serializes it
    /// with [`Terminal::vt_write`]: the snapshot reflects every byte written
    /// so far, including an unfinished escape sequence (its continuation).
    /// Fails while the unfinished sequence is longer than
    /// [`crate::SNAPSHOT_CONTINUATION_MAX_BYTES`].
    pub fn encode_snapshot(&self, phase: SnapshotPhase) -> Result<Vec<u8>> {
        encode_raw(self.raw(), phase)
    }

    /// The divergence check of a local-history READY: the primary screen's
    /// history row count and a digest of the 64 history rows directly above
    /// the READY seam (codepoints and wrap flags, no styles). Call it
    /// directly after [`Terminal::encode_snapshot`] with no terminal change
    /// in between. A viewer that reflowed its own copy of the history
    /// compares both after its reflow.
    ///
    /// Computed by libghostty-vt `ghostty_terminal_history_digest` (digest
    /// version [`HISTORY_DIGEST_VERSION`]). `None` when it fails; the caller
    /// then sends a READY with its full history instead.
    pub fn history_digest(&self) -> Option<HistoryDigest> {
        let mut rows = 0u64;
        let mut digest = vec![0u8; sys::GHOSTTY_TERMINAL_HISTORY_DIGEST_LEN as usize];
        // The out-pointers are valid for the call and `digest.len()` is the
        // length the API requires; the caller owns the terminal (`&self`).
        let result = unsafe {
            sys::ghostty_terminal_history_digest(
                self.raw(),
                &mut rows,
                digest.as_mut_ptr(),
                digest.len(),
            )
        };
        check(result).ok()?;
        Some(HistoryDigest { rows, digest })
    }
}

impl Terminal {
    /// The screen digest of the active screen (libghostty-vt
    /// `ghostty_terminal_screen_digest`, version [`SCREEN_DIGEST_VERSION`]):
    /// which screen is active, its grid, the cursor in the active area and
    /// one hash per active row over codepoints, width markers and wrap
    /// flags, with no colors, styles or cursor style. A mirror that applies
    /// its own color and cursor policy computes the same values for the same
    /// bytes (`ghostty_surface_screen_digest`), so it can compare this with
    /// its own screen and name the rows that differ. `None` when it fails.
    pub fn screen_digest(&self) -> Option<ScreenDigest> {
        // SAFETY: an all-zero GhosttyTerminalScreenDigest is valid plain
        // data; `size` is set before the call (the sized-struct ABI).
        let mut header: sys::GhosttyTerminalScreenDigest = unsafe { std::mem::zeroed() };
        header.size = size_of::<sys::GhosttyTerminalScreenDigest>();
        let mut rows = vec![0u64; usize::from(self.rows())];
        for _ in 0..2 {
            // The pointers are valid for the call and `rows.len()` is the
            // slice's length; the caller owns the terminal (`&self`).
            let result = unsafe {
                sys::ghostty_terminal_screen_digest(
                    self.raw(),
                    &mut header,
                    rows.as_mut_ptr(),
                    rows.len(),
                )
            };
            if result == sys::GHOSTTY_OUT_OF_SPACE {
                // The active screen has more rows than the terminal reports
                // (never expected): retry once with the header's count.
                rows = vec![0u64; usize::from(header.rows)];
                continue;
            }
            check(result).ok()?;
            rows.truncate(usize::from(header.rows));
            return Some(ScreenDigest {
                version: header.version,
                alternate: header.alternate,
                cols: header.cols,
                rows: header.rows,
                cursor_x: header.cursor_x,
                cursor_y: header.cursor_y,
                row_hashes: rows,
            });
        }
        None
    }
}

/// The screen digest algorithm version of [`Terminal::screen_digest`].
pub const SCREEN_DIGEST_VERSION: u32 = sys::GHOSTTY_TERMINAL_SCREEN_DIGEST_VERSION;

/// [`Terminal::screen_digest`]: the active screen's header and row hashes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenDigest {
    pub version: u32,
    /// The active screen is the alternate screen.
    pub alternate: bool,
    pub cols: u16,
    pub rows: u16,
    /// The cursor within the active area (not the viewport).
    pub cursor_x: u16,
    pub cursor_y: u16,
    /// One hash per active row, top to bottom (`rows` entries).
    pub row_hashes: Vec<u64>,
}

/// The history digest algorithm version of [`Terminal::history_digest`].
pub const HISTORY_DIGEST_VERSION: u32 = sys::GHOSTTY_TERMINAL_HISTORY_DIGEST_VERSION;

/// [`Terminal::history_digest`]: the history row count and the digest bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HistoryDigest {
    pub rows: u64,
    pub digest: Vec<u8>,
}
