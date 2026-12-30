//! [`Projection::feed`] as it was before printable ASCII went a row at a time (#84296): every
//! byte through [`Terminal::advance`]. The oracle the fast feed is checked against, in tests and
//! with the `reference` feature (the fuzz targets in `fuzz/`), never in a release build.
//!
//! Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

use crate::terminal::reference::fingerprint;
use crate::{Projection, Segment, held};

impl Projection {
    /// [`Projection::feed`] a byte at a time, as it was.
    pub fn feed_reference(&mut self, bytes: &[u8], paint: bool) -> Vec<Segment> {
        let mut segments = Vec::new();
        // New output while the reader is back in the held rows (Claude
        // Code's spinner repaints several times a second while it works,
        // which is when one reads back): the reader stays where they are.
        // In one synchronized update the surface shows the live screen, so
        // the app's bytes draw on what they expect, takes them, then shows
        // the same held rows again. The reader's place is kept in rows ever
        // held, so rows held meanwhile do not move what they read. After a
        // pan past the held rows the app's answer is what they asked for:
        // that shows live.
        let reading = (self.alt_back > 0 && self.term.is_alternate() && !self.alt_forwarded)
            .then(|| self.term.held.pushed().saturating_sub(self.alt_back as u64));
        let mut sync_open = false;
        if reading.is_some() {
            let mut live = held::paint_live(&self.term);
            live.truncate(live.len().saturating_sub(b"\x1b[?2026l".len()));
            segments.push(Segment::Raw(live));
            sync_open = true;
        } else {
            let live = self.alt_return_live();
            if !live.is_empty() {
                segments.push(Segment::Raw(live));
            }
        }
        let mut raw_start: Option<usize> = self.term.is_alternate().then_some(0);
        for (i, &byte) in bytes.iter().enumerate() {
            let was = self.term.is_alternate();
            self.term.advance(byte);
            let now = self.term.is_alternate();
            if was == now {
                continue;
            }
            if now {
                // Entering: what the primary screen drew so far, then the switch.
                if let Some(paint) = self.paint() {
                    segments.push(paint);
                }
                self.term.passthrough.clear();
                segments.push(Segment::Alternate(true));
                // The mode it was entered with (47 and 1047 neither save the
                // cursor nor clear as 1049 does).
                segments.push(Segment::Raw(format!("\x1b[?{}h", self.term.alt_mode).into_bytes()));
                raw_start = Some(i.saturating_add(1));
            } else {
                let start = raw_start.take().unwrap_or(0);
                let mut raw = bytes.get(start..=i).unwrap_or_default().to_vec();
                if std::mem::take(&mut sync_open) {
                    raw.extend_from_slice(b"\x1b[?2026l");
                }
                self.alt_back = 0;
                self.alt_fraction = 0.0;
                segments.push(Segment::Raw(raw));
                self.term.passthrough.clear();
                segments.push(Segment::Alternate(false));
                // The phone's primary screen was drawn at another grid meanwhile
                // (rows pushed since the last paint still reach the phone).
                if let Some(view) = &mut self.view {
                    view.request_reset();
                }
            }
        }
        if let Some(start) = raw_start {
            if start < bytes.len() {
                segments.push(Segment::Raw(bytes.get(start..).unwrap_or_default().to_vec()));
            }
            self.term.passthrough.clear();
        } else if paint && let Some(paint) = self.paint() {
            segments.push(paint);
        }
        if self.term.is_alternate() {
            self.term.observe_held();
        }
        if std::mem::take(&mut sync_open) {
            match reading {
                Some(anchor) if self.term.is_alternate() && !self.term.held.is_empty() => {
                    let held = &self.term.held;
                    let back =
                        usize::try_from(held.pushed().saturating_sub(anchor)).unwrap_or(usize::MAX);
                    self.alt_back = back.clamp(1, held.len());
                    segments.push(Segment::Raw(held::paint_back(&self.term, held, self.alt_back)));
                }
                _ => {
                    // What was held is gone (the app cleared it): live.
                    self.alt_back = 0;
                    self.alt_fraction = 0.0;
                    let mut end = held::paint_live(&self.term);
                    if !self.term.is_alternate() {
                        end = b"\x1b[?2026l".to_vec();
                    }
                    segments.push(Segment::Raw(end));
                }
            }
        }
        segments
    }
}

/// One differential case: the host grid, the phone's viewport, the program's bytes and where
/// the link splits them, and which chunks paint.
#[derive(Debug, Clone)]
pub struct FeedCase {
    pub cols: usize,
    pub rows: usize,
    pub history: usize,
    pub viewport: Option<(usize, usize)>,
    pub bytes: Vec<u8>,
    /// Chunk lengths, cycled; 0 reads as 1.
    pub chunks: Vec<usize>,
    /// Paint at every chunk, else once at the end.
    pub paint_each: bool,
    /// Pan the alternate screen's held rows by this many rows after every third chunk (back,
    /// then forward), so feeds run with the reader back in the held rows.
    pub pan: Option<f64>,
}

/// Output pieces that stress the row-at-a-time path: runs that end at and past the right
/// margin, wide glyphs and their halves, combining marks, SGR, cursor moves, insert and
/// replace, scroll regions, tabs, the alternate screen, DEC special graphics, autowrap off,
/// grapheme clustering off, and sequences and UTF-8 split anywhere.
pub const PIECES: &[&[u8]] = &[
    b"a",
    b"hello",
    b"The quick brown fox jumps over the lazy dog",
    b" ",
    b"~~~~~~~~~~~~~~~~",
    b"0123456789",
    b"\r",
    b"\n",
    b"\r\n",
    b"\t",
    b"\t\t\t",
    b"\x08",
    b"\x07",
    b"\x1b[m",
    b"\x1b[1;31m",
    b"\x1b[38;5;208m",
    b"\x1b[48;2;10;20;30m",
    b"\x1b[7m",
    b"\x1b[H",
    b"\x1b[3;5H",
    b"\x1b[1;200H",
    b"\x1b[2J",
    b"\x1b[K",
    b"\x1b[1K",
    b"\x1b[2@",
    b"\x1b[3P",
    b"\x1b[2L",
    b"\x1b[M",
    b"\x1b[3X",
    b"\x1b[2S",
    b"\x1b[T",
    b"\x1b[2;4r",
    b"\x1b[r",
    b"\x1b[3b",
    b"\x1b[5G",
    b"\x1b[3g",
    b"\x1bH",
    b"\x1b[2I",
    b"\x1b[Z",
    b"\x1b[?1049h",
    b"\x1b[?1049l",
    b"\x1b[?47h",
    b"\x1b[?47l",
    b"\x1b[?7l",
    b"\x1b[?7h",
    b"\x1b[4h",
    b"\x1b[4l",
    b"\x1b[20h",
    b"\x1b[20l",
    b"\x1b[?2027l",
    b"\x1b[?2027h",
    b"\x1b[?6h",
    b"\x1b[?6l",
    b"\x1b[?2026h",
    b"\x1b[?2026l",
    b"\x1b(0",
    b"\x1b(B",
    b"\x1b)0",
    b"\x0e",
    b"\x0f",
    b"\x1b7",
    b"\x1b8",
    b"\x1bM",
    b"\x1bD",
    b"\x1bE",
    b"\x1bc",
    b"\x1b]8;;https://example.com\x07",
    b"\x1b]8;;\x1b\\",
    b"\x1b]133;A\x07",
    b"\x1b]133;B\x07",
    b"\x1b]133;C\x07",
    b"\x1b]0;title\x07",
    b"\x1bP+q544e\x1b\\",
    b"\x1b[6n",
    b"\x1b[",
    b"\x1b",
    b"\x1b[12",
    "\u{4e2d}\u{6587}".as_bytes(),
    "\u{1f44d}".as_bytes(),
    "e\u{301}".as_bytes(),
    "\u{301}".as_bytes(),
    "\u{2764}\u{fe0f}".as_bytes(),
    "\u{fe0f}".as_bytes(),
    "\u{200d}".as_bytes(),
    "\u{1f468}\u{200d}\u{1f469}".as_bytes(),
    "\u{1f1fa}\u{1f1f8}".as_bytes(),
    "\u{e9}".as_bytes(),
    b"\xff",
    b"\xe4\xb8",
    b"\xc3",
    b"\x80",
    b"\x7f",
];

/// A case from arbitrary bytes (the fuzz target's input): every byte string is a valid case.
/// Bytes past the header pick [`PIECES`] (below 0xC0) or go through raw.
pub fn case_from_bytes(data: &[u8]) -> FeedCase {
    let byte = |i: usize| data.get(i).copied().unwrap_or(0);
    let cols = 1 + usize::from(byte(0) % 16);
    let rows = 1 + usize::from(byte(1) % 8);
    let history = usize::from(byte(2) % 12);
    let viewport = match byte(3) % 4 {
        0 => None,
        1 => Some((cols, rows)),
        2 => Some((1usize.saturating_add(cols >> 1), rows.saturating_add(1))),
        _ => Some((cols.saturating_add(3), 1usize.saturating_add(rows >> 1))),
    };
    let chunks = vec![
        1 + usize::from(byte(4) % 64),
        1 + usize::from(byte(5) % 7),
        1 + usize::from(byte(6) % 200),
    ];
    let paint_each = byte(7) & 1 == 1;
    let pan = (byte(7) & 2 == 2).then(|| f64::from(byte(7) >> 2) / 8.0);
    let mut bytes = Vec::new();
    let mut rest = data.get(8..).unwrap_or_default().iter();
    while let Some(&pick) = rest.next() {
        if pick < 0xC0 {
            bytes.extend_from_slice(
                PIECES
                    .get(usize::from(pick).checked_rem(PIECES.len()).unwrap_or(0))
                    .copied()
                    .unwrap_or(b""),
            );
        } else if let Some(&raw) = rest.next() {
            bytes.push(raw);
        }
    }
    FeedCase { cols, rows, history, viewport, bytes, chunks, paint_each, pan }
}

/// Both feeds' output for `case`, chunk by chunk, then the flush and a fresh paint of
/// everything (a reset), and the terminal's whole state.
fn run(case: &FeedCase, fast: bool) -> (Vec<Vec<Segment>>, String) {
    let mut projection = Projection::new(case.cols, case.rows, case.history);
    let mut out = Vec::new();
    if let Some((cols, rows)) = case.viewport {
        out.push(projection.set_viewport(cols, rows));
    }
    let mut at = 0;
    let mut chunk = 0usize;
    while at < case.bytes.len() {
        let len = case
            .chunks
            .get(chunk.checked_rem(case.chunks.len().max(1)).unwrap_or(0))
            .copied()
            .unwrap_or(1)
            .max(1);
        chunk = chunk.saturating_add(1);
        let end = at.saturating_add(len).min(case.bytes.len());
        let piece = case.bytes.get(at..end).unwrap_or_default();
        out.push(if fast {
            projection.feed(piece, case.paint_each)
        } else {
            projection.feed_reference(piece, case.paint_each)
        });
        at = end;
        if let Some(rows) = case.pan
            && chunk.is_multiple_of(3)
        {
            let back = projection.alt_pan(rows);
            out.push(vec![Segment::Raw(format!("{back:?}").into_bytes())]);
            if chunk.is_multiple_of(2) {
                let forward = projection.alt_pan(-rows / 2.0);
                out.push(vec![Segment::Raw(format!("{forward:?}").into_bytes())]);
            }
        }
    }
    out.push(projection.flush());
    out.push(vec![Segment::Raw(projection.take_replies())]);
    projection.request_reset();
    out.push(projection.paint().into_iter().collect());
    (out, fingerprint(projection.terminal()))
}

/// The differential property: the fast feed and the byte-at-a-time feed give the phone the
/// same segments and leave the same terminal. `Err` names the first difference and the case.
pub fn check_case(case: &FeedCase) -> Result<(), String> {
    let (fast_out, fast_state) = run(case, true);
    let (slow_out, slow_state) = run(case, false);
    if fast_state != slow_state || fast_out != slow_out {
        let first = fast_out.iter().zip(&slow_out).position(|(a, b)| a != b);
        return Err(format!(
            "fast feed differs from byte-at-a-time (first differing chunk {first:?}) \
             for {cols}x{rows} history {history} viewport {viewport:?} chunks {chunks:?} \
             paint_each {paint_each} pan {pan:?}: bytes {bytes:?}\nfast  {fast_state}\nslow  {slow_state}",
            cols = case.cols,
            rows = case.rows,
            history = case.history,
            viewport = case.viewport,
            chunks = case.chunks,
            paint_each = case.paint_each,
            pan = case.pan,
            bytes = String::from_utf8_lossy(&case.bytes),
        ));
    }
    Ok(())
}

/// [`check_case`] over a case built from arbitrary bytes: the fuzz target's property.
pub fn check_bytes(data: &[u8]) -> Result<(), String> {
    check_case(&case_from_bytes(data))
}
