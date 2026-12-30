//! Prediction inside a full-screen application (the alternate screen), the
//! way mosh does it: a typed key is predicted at a cell, and only the
//! application printing that character in that cell confirms it.
//!
//! The primary-screen engine reads output as a stream: the echo of a key is
//! the next byte, and anything else ends the run. An agent's TUI (Codex, Claude
//! Code) never echoes that way. It redraws: it moves the cursor to the input
//! box, prints the key among styling, redraws a spinner or a transcript
//! elsewhere, and parks the cursor back after the key. So here the output is
//! followed with a cursor model instead, and only what lands in a predicted
//! cell counts: the transcript streaming above the input box is ignored.
//!
//! Never drawn unless the run is armed: two keys in a row confirmed in their
//! cell. An application that does not echo (vim's normal mode, a pager, a
//! password field) never confirms, so it never sees a glyph. A different
//! visible character printed in a predicted cell is a mismatch: everything is
//! withdrawn and the run starts over from no confirmations. A key the model
//! does not place (Return, an arrow, a chord) withdraws and needs one fresh
//! confirmation. A blank printed in a predicted cell is an older frame being
//! repainted, not a contradiction: it leaves the prediction in place.
//!
//! Positions come from the output alone. The model starts at an arbitrary
//! origin on entering the screen, which is fine: only differences between the
//! cursor and a predicted cell are ever used, and an absolute move (`CUP`) that
//! changes the origin under predictions in flight shows up as their echo
//! landing elsewhere, which expires or mismatches them.

use crate::glyph::{PredictedGlyph, Standing};
use crate::scanner::count_printable_ascii;
use std::time::Duration;

/// A key sent, waiting for the application to print it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Pending {
    row: i32,
    column: i32,
    character: u8,
    typed_at: Duration,
    /// Whether it was drawn; only these misfire visibly.
    is_displayed: bool,
}

/// An echo seen in its cell, drawn until the frame carrying it is presented.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Held {
    row: i32,
    column: i32,
    character: u8,
    confirmed_at: Duration,
}

/// What one chunk of output did to the predictions.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Reconciled {
    /// Round trips of the keys confirmed, for the latency estimate.
    pub confirmed: Vec<Duration>,
    /// A visible character contradicted a prediction.
    pub mismatched: bool,
    /// A drawn glyph went (a mismatch or a mode switch).
    pub withdrew_displayed: bool,
    /// The alternate screen was entered (`true`) or left.
    pub switched: Option<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Parse {
    Ground,
    Escape,
    /// `ESC (`, `ESC )` and friends: one more byte names a character set.
    Designate,
    Csi,
    /// OSC, DCS, APC, PM, SOS: runs to BEL or `ESC \`.
    Text,
    TextEscape,
    /// Inside a UTF-8 sequence, with this many bytes to go.
    Utf8(u8),
}

const STRING_LIMIT: usize = 64;

#[derive(Clone, Debug)]
pub(crate) struct FullScreenEcho {
    parse: Parse,
    params: [u8; STRING_LIMIT],
    params_len: u8,
    row: i32,
    column: i32,
    saved: (i32, i32),
    /// The code point being decoded, for its width.
    code_point: u32,
    pending: std::collections::VecDeque<Pending>,
    held: Vec<Held>,
    /// Keys confirmed in their cell in a row; drawing starts at two.
    streak: u32,
}

impl Default for FullScreenEcho {
    fn default() -> Self {
        Self::new()
    }
}

#[inline]
const fn is_active_csi_final(byte: u8) -> bool {
    matches!(
        byte,
        b'h' | b'l'
            | b'A'
            | b'B'
            | b'e'
            | b'C'
            | b'a'
            | b'D'
            | b'E'
            | b'F'
            | b'G'
            | b'`'
            | b'H'
            | b'f'
            | b'd'
            | b's'
            | b'u'
            | b'r'
    )
}

#[inline]
fn parse_csi_i32(bytes: &[u8]) -> i32 {
    if bytes.is_empty() {
        return 0;
    }
    if bytes.len() <= 9 && bytes.iter().all(u8::is_ascii_digit) {
        let mut value: i32 = 0;
        for &byte in bytes {
            value = value.wrapping_mul(10).wrapping_add(i32::from(byte.wrapping_sub(b'0')));
        }
        return value;
    }
    std::str::from_utf8(bytes).ok().and_then(|s| s.parse::<i32>().ok()).unwrap_or(0)
}

#[inline]
fn strip_private_prefix(params: &[u8]) -> &[u8] {
    let mut skip = 0usize;
    for &byte in params {
        if !matches!(byte, b'?' | b'>' | b'<' | b'=') {
            break;
        }
        skip = skip.saturating_add(1);
    }
    params.get(skip..).unwrap_or_default()
}

impl FullScreenEcho {
    pub(crate) fn new() -> Self {
        Self {
            parse: Parse::Ground,
            params: [0; STRING_LIMIT],
            params_len: 0,
            row: 0,
            column: 0,
            saved: (0, 0),
            code_point: 0,
            pending: std::collections::VecDeque::new(),
            held: Vec::new(),
            streak: 0,
        }
    }

    #[inline]
    fn push_params_slice(&mut self, bytes: &[u8]) {
        let current = usize::from(self.params_len);
        let room = STRING_LIMIT.saturating_sub(current);
        let take = bytes.len().min(room);
        if take > 0
            && let (Some(dst), Some(src)) =
                (self.params.get_mut(current..current.saturating_add(take)), bytes.get(..take))
        {
            dst.copy_from_slice(src);
            self.params_len = u8::try_from(current.saturating_add(take)).unwrap_or(self.params_len);
        }
    }

    pub(crate) fn is_armed(&self) -> bool {
        self.streak >= 2
    }

    /// A printable key. Drawn when `display` (the engine is predicting and the
    /// run here is armed). Answers whether something new is drawn.
    pub(crate) fn typed(&mut self, byte: u8, now: Duration, display: bool, limit: usize) -> bool {
        if self.pending.len() >= limit {
            return self.withdraw_all();
        }
        // After the newest key still in flight on this row, else at the
        // cursor: one left elsewhere (typed before the screen was placed)
        // says nothing about this row.
        let column = match self.pending.back() {
            Some(last) if last.row == self.row => last.column.wrapping_add(1),
            _ => self.column,
        };
        let display = display && self.is_armed();
        self.pending.push_back(Pending {
            row: self.row,
            column,
            character: byte,
            typed_at: now,
            is_displayed: display,
        });
        display
    }

    /// A key whose effect is not modelled: what was predicted cannot be
    /// placed any more, and the next key needs its own confirmation first.
    pub(crate) fn typed_unmodelled(&mut self) -> bool {
        self.streak = self.streak.min(1);
        self.withdraw_all()
    }

    /// Output lost, the grid resized: nothing can be placed, nor trusted.
    pub(crate) fn lost_track(&mut self) -> bool {
        self.streak = 0;
        self.withdraw_all()
    }

    /// Drops every prediction; answers whether one was drawn.
    pub(crate) fn withdraw_all(&mut self) -> bool {
        let drew = self.pending.iter().any(|p| p.is_displayed) || !self.held.is_empty();
        self.pending.clear();
        self.held.clear();
        drew
    }

    /// Zero-allocation equivalent of `!self.glyphs().is_empty()`.
    pub(crate) fn has_glyphs(&self) -> bool {
        if self.pending.is_empty() && self.held.is_empty() {
            return false;
        }
        let mut any_pending = false;
        for pending in self.pending.iter().filter(|p| p.is_displayed) {
            if pending.row != self.row {
                return false;
            }
            any_pending = true;
        }
        any_pending || self.held.iter().any(|held| held.row == self.row)
    }

    /// Glyphs at offsets from the live cursor. Nothing when the cursor is not
    /// on the row the predictions are on: the application parked it elsewhere
    /// and the overlay, which anchors on the cursor, cannot place them.
    pub(crate) fn glyphs(&self) -> Vec<PredictedGlyph> {
        if self.pending.is_empty() && self.held.is_empty() {
            return Vec::new();
        }
        let mut drawn = Vec::with_capacity(self.held.len().saturating_add(self.pending.len()));
        for held in &self.held {
            if held.row == self.row {
                drawn.push(PredictedGlyph {
                    character: held.character,
                    offset: held.column.wrapping_sub(self.column),
                    standing: Standing::Confirmed,
                });
            }
        }
        for pending in self.pending.iter().filter(|p| p.is_displayed) {
            if pending.row != self.row {
                return Vec::new();
            }
            drawn.push(PredictedGlyph {
                character: pending.character,
                offset: pending.column.wrapping_sub(self.column),
                standing: Standing::Speculative,
            });
        }
        drawn
    }

    /// Withdraws predictions older than `lifetime` (the application never
    /// printed them: it does not echo, or echoes somewhere else), and held
    /// confirmations older than `hold`. Answers whether a drawn glyph went.
    pub(crate) fn expire(&mut self, now: Duration, lifetime: Duration, hold: Duration) -> bool {
        if self.pending.is_empty() && self.held.is_empty() {
            return false;
        }
        let mut changed = false;
        if self.pending.iter().any(|p| now >= p.typed_at.saturating_add(lifetime)) {
            // An echo that never came means echo is off or lands elsewhere.
            self.streak = 0;
            changed = self.pending.iter().any(|p| p.is_displayed);
            self.pending.clear();
        }
        let before = self.held.len();
        self.held.retain(|h| now < h.confirmed_at.saturating_add(hold));
        changed || self.held.len() != before
    }

    /// A frame reached the screen: held confirmations are now real cells.
    pub(crate) fn presented_frame(&mut self) -> bool {
        let had = !self.held.is_empty();
        self.held.clear();
        had
    }

    /// The earliest instant something drawn changes on its own.
    pub(crate) fn next_expiry(&self, lifetime: Duration, hold: Duration) -> Option<Duration> {
        let pending = self
            .pending
            .iter()
            .filter(|p| p.is_displayed)
            .map(|p| p.typed_at.saturating_add(lifetime))
            .min();
        let held = self.held.iter().map(|h| h.confirmed_at.saturating_add(hold)).min();
        [pending, held].into_iter().flatten().min()
    }

    #[inline]
    fn row_has_pending(&self) -> bool {
        !self.pending.is_empty() && self.pending.iter().any(|p| p.row == self.row)
    }

    /// Follows the cursor through `bytes` and settles each prediction whose
    /// cell the application printed.
    pub(crate) fn observe(&mut self, bytes: &[u8], now: Duration) -> Reconciled {
        let mut result = Reconciled::default();
        let mut rest = bytes;
        while !rest.is_empty() {
            match self.parse {
                Parse::Ground => {
                    let row_pending = self.row_has_pending();
                    if !row_pending {
                        // Tight steady-state inner loop when the cursor row has no pending keys:
                        // skips printable runs (16-byte SWAR), common SGR/erase CSIs, CR/LF,
                        // and complete 2/3-byte UTF-8 glyphs without outer state-machine churn.
                        loop {
                            let run = count_printable_ascii(rest);
                            if run > 0 {
                                self.column = self
                                    .column
                                    .wrapping_add(i32::try_from(run).unwrap_or(i32::MAX));
                                rest = rest.get(run..).unwrap_or_default();
                            }
                            let Some(&b0) = rest.first() else { break };
                            match b0 {
                                0x1B => {
                                    if rest.get(1) != Some(&b'[') {
                                        break;
                                    }
                                    let after_csi = rest.get(2..).unwrap_or_default();
                                    // Fast-skip common inactive CSIs (0/1/2-digit SGR and EL).
                                    match after_csi {
                                        [b'm' | b'K', tail @ ..] => {
                                            rest = tail;
                                            continue;
                                        }
                                        [b'0'..=b'9', b'm' | b'K', tail @ ..] => {
                                            rest = tail;
                                            continue;
                                        }
                                        [b'0'..=b'9', b'0'..=b'9', b'm', tail @ ..] => {
                                            rest = tail;
                                            continue;
                                        }
                                        _ => {}
                                    }
                                    let mut pos = 0usize;
                                    let mut final_byte = None;
                                    for &byte in after_csi {
                                        if (0x40..=0x7E).contains(&byte) {
                                            final_byte = Some(byte);
                                            break;
                                        }
                                        pos = pos.saturating_add(1);
                                    }
                                    let Some(final_byte) = final_byte else {
                                        self.params_len = 0;
                                        self.push_params_slice(after_csi);
                                        self.parse = Parse::Csi;
                                        rest = &[];
                                        break;
                                    };
                                    let param_bytes = after_csi.get(..pos).unwrap_or_default();
                                    rest =
                                        after_csi.get(pos.saturating_add(1)..).unwrap_or_default();
                                    if is_active_csi_final(final_byte) {
                                        let capped = param_bytes
                                            .get(..param_bytes.len().min(STRING_LIMIT))
                                            .unwrap_or_default();
                                        self.csi_params(capped, final_byte, &mut result);
                                        if self.row_has_pending() {
                                            break;
                                        }
                                    }
                                }
                                b'\r' => {
                                    self.column = 0;
                                    rest = rest.get(1..).unwrap_or_default();
                                }
                                b'\n' | 0x0B | 0x0C => {
                                    self.row = self.row.wrapping_add(1);
                                    rest = rest.get(1..).unwrap_or_default();
                                    if self.row_has_pending() {
                                        break;
                                    }
                                }
                                0xE0..=0xEF => {
                                    if let Some(&[u0, u1, u2]) = rest.first_chunk::<3>()
                                        && (u1 & 0xC0) == 0x80
                                        && (u2 & 0xC0) == 0x80
                                    {
                                        let cp = (u32::from(u0 & 0x0F) << 12)
                                            | (u32::from(u1 & 0x3F) << 6)
                                            | u32::from(u2 & 0x3F);
                                        self.column = self.column.wrapping_add(cell_width(cp));
                                        rest = rest.get(3..).unwrap_or_default();
                                        continue;
                                    }
                                    break;
                                }
                                0xC0..=0xDF => {
                                    if let Some(&[u0, u1]) = rest.first_chunk::<2>()
                                        && (u1 & 0xC0) == 0x80
                                    {
                                        let cp = (u32::from(u0 & 0x1F) << 6) | u32::from(u1 & 0x3F);
                                        self.column = self.column.wrapping_add(cell_width(cp));
                                        rest = rest.get(2..).unwrap_or_default();
                                        continue;
                                    }
                                    break;
                                }
                                _ => break,
                            }
                        }
                        if rest.is_empty() || self.parse != Parse::Ground {
                            continue;
                        }
                    }
                    if rest.get(..2) == Some(&[0x1B, b'[']) {
                        let after_csi = rest.get(2..).unwrap_or_default();
                        let mut pos = 0usize;
                        let mut final_byte = None;
                        for &byte in after_csi {
                            if (0x40..=0x7E).contains(&byte) {
                                final_byte = Some(byte);
                                break;
                            }
                            pos = pos.saturating_add(1);
                        }
                        if let Some(final_byte) = final_byte {
                            let param_bytes = after_csi.get(..pos).unwrap_or_default();
                            rest = after_csi.get(pos.saturating_add(1)..).unwrap_or_default();
                            if is_active_csi_final(final_byte) {
                                let capped = param_bytes
                                    .get(..param_bytes.len().min(STRING_LIMIT))
                                    .unwrap_or_default();
                                self.csi_params(capped, final_byte, &mut result);
                            }
                            continue;
                        }
                        self.params_len = 0;
                        self.push_params_slice(after_csi);
                        self.parse = Parse::Csi;
                        break;
                    }
                    let Some((&byte, after)) = rest.split_first() else { break };
                    rest = after;
                    self.ground(byte, now, &mut result);
                }
                Parse::Csi => {
                    let mut pos = 0usize;
                    let mut final_byte = None;
                    for &byte in rest {
                        if (0x40..=0x7E).contains(&byte) {
                            final_byte = Some(byte);
                            break;
                        }
                        pos = pos.saturating_add(1);
                    }
                    let Some(final_byte) = final_byte else {
                        self.push_params_slice(rest);
                        break;
                    };
                    self.parse = Parse::Ground;
                    let param_bytes = rest.get(..pos).unwrap_or_default();
                    rest = rest.get(pos.saturating_add(1)..).unwrap_or_default();
                    if is_active_csi_final(final_byte) {
                        if self.params_len == 0 {
                            let capped = param_bytes
                                .get(..param_bytes.len().min(STRING_LIMIT))
                                .unwrap_or_default();
                            self.csi_params(capped, final_byte, &mut result);
                        } else {
                            self.push_params_slice(param_bytes);
                            self.csi(final_byte, &mut result);
                        }
                    }
                }
                Parse::Text => match memchr::memchr2(0x07, 0x1B, rest) {
                    Some(pos) => {
                        let hit = rest.get(pos).copied().unwrap_or(0x07);
                        self.parse = if hit == 0x07 { Parse::Ground } else { Parse::TextEscape };
                        rest = rest.get(pos.saturating_add(1)..).unwrap_or_default();
                    }
                    None => break,
                },
                _ => {
                    let Some((&byte, after)) = rest.split_first() else { break };
                    rest = after;
                    self.step(byte, now, &mut result);
                }
            }
        }
        // A TUI prints nothing for a typed space: the cell is already blank,
        // so it only parks the cursor past it. The oldest keys, while they
        // are spaces the cursor now sits beyond on their row, are done.
        while let Some(&first) = self.pending.front() {
            if first.character != b' ' || first.row != self.row || self.column <= first.column {
                break;
            }
            self.pending.pop_front();
            result.confirmed.push(now.saturating_sub(first.typed_at));
        }
        result
    }

    fn step(&mut self, byte: u8, now: Duration, result: &mut Reconciled) {
        match self.parse {
            Parse::Ground => self.ground(byte, now, result),
            Parse::Utf8(left) => {
                if byte & 0xC0 != 0x80 {
                    // A broken sequence: count what was started, then reparse.
                    self.parse = Parse::Ground;
                    self.print_wide(0x20, now, result);
                    self.ground(byte, now, result);
                    return;
                }
                self.code_point = (self.code_point << 6) | u32::from(byte & 0x3F);
                if left > 1 {
                    self.parse = Parse::Utf8(left.saturating_sub(1));
                } else {
                    self.parse = Parse::Ground;
                    self.print_wide(self.code_point, now, result);
                }
            }
            Parse::Escape => self.escape(byte, result),
            Parse::Designate => self.parse = Parse::Ground,
            Parse::Csi => {
                if (0x40..=0x7E).contains(&byte) {
                    self.parse = Parse::Ground;
                    self.csi(byte, result);
                } else if let Some(slot) = self.params.get_mut(usize::from(self.params_len)) {
                    *slot = byte;
                    self.params_len = self.params_len.saturating_add(1);
                }
            }
            Parse::Text => match byte {
                0x07 => self.parse = Parse::Ground,
                0x1B => self.parse = Parse::TextEscape,
                _ => {}
            },
            Parse::TextEscape => {
                self.parse = if byte == b'\\' { Parse::Ground } else { Parse::Text };
            }
        }
    }

    #[inline]
    fn ground(&mut self, byte: u8, now: Duration, result: &mut Reconciled) {
        match byte {
            0x1B => self.parse = Parse::Escape,
            b'\r' => self.column = 0,
            b'\n' | 0x0B | 0x0C => self.row = self.row.wrapping_add(1),
            0x08 => self.column = self.column.wrapping_sub(1).max(0),
            b'\t' => {
                self.column =
                    self.column.checked_div(8).unwrap_or(0).wrapping_add(1).wrapping_mul(8);
            }
            0x20..=0x7E => self.print(byte, now, result),
            0xC0..=0xDF => {
                self.code_point = u32::from(byte & 0x1F);
                self.parse = Parse::Utf8(1);
            }
            0xE0..=0xEF => {
                self.code_point = u32::from(byte & 0x0F);
                self.parse = Parse::Utf8(2);
            }
            0xF0..=0xF7 => {
                self.code_point = u32::from(byte & 0x07);
                self.parse = Parse::Utf8(3);
            }
            _ => {}
        }
    }

    fn escape(&mut self, byte: u8, result: &mut Reconciled) {
        self.parse = Parse::Ground;
        match byte {
            b'[' => {
                self.params_len = 0;
                self.parse = Parse::Csi;
            }
            b']' | b'P' | b'_' | b'^' | b'X' => self.parse = Parse::Text,
            b'(' | b')' | b'*' | b'+' | b'-' | b'.' | b'/' | b'#' | b'%' => {
                self.parse = Parse::Designate;
            }
            b'7' => self.saved = (self.row, self.column),
            b'8' => (self.row, self.column) = self.saved,
            b'D' => self.row = self.row.wrapping_add(1),
            b'E' => {
                self.row = self.row.wrapping_add(1);
                self.column = 0;
            }
            b'M' => self.row = self.row.wrapping_sub(1),
            b'c' => {
                self.row = 0;
                self.column = 0;
                result.switched = Some(false);
                self.switch_screen(result);
            }
            _ => {}
        }
    }

    fn csi(&mut self, final_byte: u8, result: &mut Reconciled) {
        let len = usize::from(self.params_len);
        let copy = self.params;
        let params = copy.get(..len).unwrap_or_default();
        self.csi_params(params, final_byte, result);
    }

    #[inline]
    fn csi_params(&mut self, params: &[u8], final_byte: u8, result: &mut Reconciled) {
        let private = params.first().is_some_and(|b| matches!(b, b'?' | b'>' | b'<' | b'='));
        if private {
            if matches!(final_byte, b'h' | b'l') {
                let body = strip_private_prefix(params);
                if body
                    .split(|&b| b == b';' || b == b':')
                    .any(|tok| matches!(parse_csi_i32(tok), 47 | 1047 | 1049))
                {
                    result.switched = Some(final_byte == b'h');
                    self.switch_screen(result);
                }
            }
            return;
        }
        // Only intermediates-free sequences move the cursor as below.
        if params.iter().any(|b| (0x20..=0x2F).contains(b)) {
            return;
        }
        match final_byte {
            b's' => {
                self.saved = (self.row, self.column);
                return;
            }
            b'u' => {
                (self.row, self.column) = self.saved;
                return;
            }
            // Setting the scroll region homes the cursor.
            b'r' => {
                self.row = 0;
                self.column = 0;
                return;
            }
            _ => {}
        }
        let mut parts = params.split(|&b| b == b';' || b == b':');
        let n0 = parts.next().map_or(0, parse_csi_i32).max(1);
        match final_byte {
            b'A' => self.row = self.row.wrapping_sub(n0),
            b'B' | b'e' => self.row = self.row.wrapping_add(n0),
            b'C' | b'a' => self.column = self.column.wrapping_add(n0),
            b'D' => self.column = self.column.wrapping_sub(n0).max(0),
            b'E' => {
                self.row = self.row.wrapping_add(n0);
                self.column = 0;
            }
            b'F' => {
                self.row = self.row.wrapping_sub(n0);
                self.column = 0;
            }
            b'G' | b'`' => self.column = n0.wrapping_sub(1),
            b'H' | b'f' => {
                let n1 = parts.next().map_or(0, parse_csi_i32).max(1);
                self.row = n0.wrapping_sub(1);
                self.column = n1.wrapping_sub(1);
            }
            b'd' => self.row = n0.wrapping_sub(1),
            _ => {}
        }
    }

    fn switch_screen(&mut self, result: &mut Reconciled) {
        self.streak = 0;
        result.withdrew_displayed |= self.withdraw_all();
    }

    fn print_wide(&mut self, code_point: u32, now: Duration, result: &mut Reconciled) {
        let width = cell_width(code_point);
        if width == 0 {
            return;
        }
        // Not ASCII, so never what was predicted: a visible character here
        // contradicts a prediction in this cell.
        self.settle(None, now, result);
        self.column = self.column.wrapping_add(width);
    }

    #[inline]
    fn print(&mut self, byte: u8, now: Duration, result: &mut Reconciled) {
        self.settle(Some(byte), now, result);
        self.column = self.column.wrapping_add(1);
    }

    /// The application printed `character` (`None`: something not ASCII) at
    /// the cursor.
    fn settle(&mut self, character: Option<u8>, now: Duration, result: &mut Reconciled) {
        let Some(index) =
            self.pending.iter().position(|p| p.row == self.row && p.column == self.column)
        else {
            return;
        };
        let Some(&pending) = self.pending.get(index) else {
            return;
        };
        if character == Some(pending.character) {
            // Keys typed before it are done too. A space was never printed
            // (see `observe`); any other key drawn but not printed in its
            // cell went somewhere else, which is a mismatch.
            let (row, column) = (pending.row, pending.column);
            for _ in 0..index {
                if let Some(earlier) = self.pending.pop_front() {
                    if earlier.character == b' ' && earlier.row == row && earlier.column < column {
                        result.confirmed.push(now.saturating_sub(earlier.typed_at));
                    } else if earlier.is_displayed {
                        self.mismatch(result);
                        return;
                    }
                }
            }
            self.pending.pop_front();
            self.streak = self.streak.saturating_add(1);
            result.confirmed.push(now.saturating_sub(pending.typed_at));
            if pending.is_displayed {
                self.held.push(Held {
                    row: pending.row,
                    column: pending.column,
                    character: pending.character,
                    confirmed_at: now,
                });
            }
        } else if character != Some(b' ') {
            // A blank there is an older frame repainted; anything visible
            // that is not the key means the key lands somewhere else.
            self.mismatch(result);
        }
    }

    fn mismatch(&mut self, result: &mut Reconciled) {
        self.streak = 0;
        result.mismatched = true;
        result.withdrew_displayed |= self.withdraw_all();
    }
}

/// Cells a code point takes: 0 for combining marks and joiners, 2 for the
/// wide ranges (CJK, Hangul, emoji), 1 otherwise. An error only offsets the
/// model's columns on that row, and only differences are ever used.
fn cell_width(code_point: u32) -> i32 {
    match code_point {
        0x0300..=0x036F | 0x200B..=0x200F | 0xFE00..=0xFE0F | 0x20D0..=0x20FF => 0,
        0x1100..=0x115F
        | 0x2E80..=0xA4CF
        | 0xAC00..=0xD7A3
        | 0xF900..=0xFAFF
        | 0xFE30..=0xFE4F
        | 0xFF00..=0xFF60
        | 0xFFE0..=0xFFE6
        | 0x1F300..=0x1F64F
        | 0x1F900..=0x1F9FF
        | 0x20000..=0x3FFFD => 2,
        _ => 1,
    }
}
