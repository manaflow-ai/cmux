//! Zero-allocation fixed-capacity state tables, SWAR byte scanners, and SGR/CSI
//! classifiers for [`crate::scanner::TerminalOutputScanner`].

use crate::scanner::OutputSignal;

pub(super) const MAXIMUM_TRACKED_MODES: usize = 16;
pub(super) const MAXIMUM_PUSHED_SGR: usize = 10;

/// Fixed-capacity bit-stack for XTPUSHSGR / XTPOPSGR conceal state (at most
/// `MAXIMUM_PUSHED_SGR` = 10 entries, oldest at bit 0).
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct ConcealStack {
    bits: u16,
    len: u8,
}

impl ConcealStack {
    pub(super) fn push(&mut self, concealed: bool) {
        if usize::from(self.len) >= MAXIMUM_PUSHED_SGR {
            self.bits >>= 1;
            self.len = self.len.saturating_sub(1);
        }
        let bit = 1u16.wrapping_shl(u32::from(self.len));
        if concealed {
            self.bits |= bit;
        } else {
            self.bits &= !bit;
        }
        self.len = self.len.saturating_add(1);
    }

    pub(super) fn pop(&mut self) -> Option<bool> {
        if self.len == 0 {
            return None;
        }
        self.len = self.len.saturating_sub(1);
        let bit = 1u16.wrapping_shl(u32::from(self.len));
        let value = (self.bits & bit) != 0;
        self.bits &= !bit;
        Some(value)
    }

    pub(super) fn clear(&mut self) {
        self.bits = 0;
        self.len = 0;
    }

    pub(super) fn restarted(self) -> Self {
        let mask = 1u16.wrapping_shl(u32::from(self.len)).wrapping_sub(1);
        Self { bits: mask, len: self.len }
    }
}

/// Reads a private mode list (`CSI ? a ; b h`) as it arrives for the modes
/// that save, restore or switch the pen, in order and whatever its length.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct ModeScan {
    value: Option<u16>,
    /// The first byte was `?`.
    is_private: bool,
    /// Any byte read yet.
    started: bool,
    /// Another marker, a colon or an intermediate: not a plain mode list.
    is_other: bool,
    /// 47, 1047, 1048 and 1049, in order, up to `MAXIMUM_TRACKED_MODES`.
    modes: [u16; MAXIMUM_TRACKED_MODES],
    modes_len: u8,
    /// More of those than fit: their order is unknown.
    is_lost: bool,
    /// A screen switch among those past the limit.
    lost_switch: bool,
}

impl ModeScan {
    #[inline]
    pub(super) fn byte(&mut self, byte: u8) {
        let first = !std::mem::replace(&mut self.started, true);
        match byte {
            b'?' if first => self.is_private = true,
            b'0'..=b'9' => {
                let digit = u16::from(byte.wrapping_sub(b'0'));
                self.value = Some(self.value.unwrap_or(0).saturating_mul(10).saturating_add(digit));
            }
            b';' => self.end_mode(),
            _ => self.is_other = true,
        }
    }

    #[inline]
    fn end_mode(&mut self) {
        if let Some(mode @ (47 | 1047 | 1048 | 1049)) = self.value.take() {
            if let Some(slot) = self.modes.get_mut(usize::from(self.modes_len)) {
                *slot = mode;
                self.modes_len = self.modes_len.saturating_add(1);
            } else {
                self.is_lost = true;
                self.lost_switch |= mode != 1048;
            }
        }
    }

    /// The modes the list named, or `None` when it is not a plain private list.
    #[inline]
    pub(super) fn finish(mut self) -> Option<([u16; MAXIMUM_TRACKED_MODES], u8, bool, bool)> {
        self.end_mode();
        (self.is_private && !self.is_other).then_some((
            self.modes,
            self.modes_len,
            self.is_lost,
            self.lost_switch,
        ))
    }
}

/// Reads an SGR's parameters as they arrive for what they do to concealment,
/// so a long one (a truecolour prompt) is never cut off by the parameter cap.
/// Colour operands (`38;5;8`, `48;2;r;g;b`) and colon subparameters are
/// skipped, so a colour number 8 or 28 is not taken for conceal or reveal.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct SgrScan {
    /// The current parameter's value, if it has digits yet.
    value: Option<u16>,
    /// Past a colon: the rest of the parameter is subparameters.
    in_subparameters: bool,
    /// A private marker or an intermediate: not a plain SGR.
    is_other: bool,
    /// Operands still to skip after `38`, `48` or `58`.
    colour: ColourOperands,
    /// The last conceal (`true`) or reveal (`false`) the sequence asks for.
    effect: Option<bool>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ColourOperands {
    #[default]
    None,
    /// The next parameter says which form: 5 (one index) or 2 (three channels).
    Selector,
    Skip(u8),
}

impl SgrScan {
    #[inline]
    pub(super) fn byte(&mut self, byte: u8) {
        match byte {
            b'0'..=b'9' if !self.in_subparameters => {
                let digit = u16::from(byte.wrapping_sub(b'0'));
                self.value = Some(self.value.unwrap_or(0).saturating_mul(10).saturating_add(digit));
            }
            b'0'..=b'9' => {}
            b':' => {
                // `38:5:8` and `4:3` carry their operands in the one parameter.
                if !self.in_subparameters && matches!(self.value, Some(38 | 48 | 58)) {
                    self.value = None;
                }
                self.in_subparameters = true;
            }
            b';' => self.end_parameter(),
            _ => self.is_other = true,
        }
    }

    #[inline]
    fn end_parameter(&mut self) {
        // An empty parameter is 0, a reset.
        let value = self.value.take().unwrap_or(0);
        let had_subparameters = std::mem::take(&mut self.in_subparameters);
        match self.colour {
            ColourOperands::Selector => {
                self.colour = match value {
                    5 => ColourOperands::Skip(1),
                    2 => ColourOperands::Skip(3),
                    _ => ColourOperands::None,
                };
                return;
            }
            ColourOperands::Skip(count) => {
                self.colour = if count > 1 {
                    ColourOperands::Skip(count.saturating_sub(1))
                } else {
                    ColourOperands::None
                };
                return;
            }
            ColourOperands::None => {}
        }
        if had_subparameters {
            // A colon colour carries its operands; `38:` with none read as 38.
            return;
        }
        match value {
            38 | 48 | 58 => self.colour = ColourOperands::Selector,
            0 | 28 => self.effect = Some(false),
            8 => self.effect = Some(true),
            _ => {}
        }
    }

    /// The conceal state after the SGR this scan read, given the state before.
    #[inline]
    pub(super) fn finish(mut self, before: bool) -> bool {
        self.end_parameter();
        if self.is_other { before } else { self.effect.unwrap_or(before) }
    }
}

/// Evaluates SGR concealment directly from a complete parameter slice without
/// touching `TerminalOutputScanner`'s streaming buffers.
#[inline]
pub(super) fn eval_sgr_slice(params: &[u8], before: bool) -> bool {
    match params {
        [] | [b'0'] | [b'0', b'0'] | [b'2', b'8'] => return false,
        [b'8'] | [b'0', b'8'] => return true,
        [b'1'..=b'7' | b'9'] | [b'0'..=b'9', b'0'..=b'9'] => return before,
        _ => {}
    }
    let mut sgr = SgrScan::default();
    for &byte in params {
        sgr.byte(byte);
    }
    sgr.finish(before)
}

const SWAR_HIGH: u64 = 0x8080_8080_8080_8080;

#[inline(always)]
const fn has_zero_byte(x: u64) -> u64 {
    x.wrapping_sub(0x0101_0101_0101_0101) & !x & SWAR_HIGH
}

/// Non-zero with bit 7 set in every lane whose byte is strictly below `0x20`.
#[inline(always)]
const fn has_ctrl_byte(w: u64) -> u64 {
    !(w | (w | SWAR_HIGH).wrapping_sub(0x2020_2020_2020_2020)) & SWAR_HIGH
}

#[inline(always)]
const fn non_printable_ascii_mask(w: u64) -> u64 {
    let hi = w & SWAR_HIGH;
    let lo7 = w & !SWAR_HIGH;
    let del = lo7.wrapping_add(0x0101_0101_0101_0101) & SWAR_HIGH;
    let ctrl = !(lo7 | SWAR_HIGH).wrapping_sub(0x2020_2020_2020_2020) & SWAR_HIGH;
    hi | del | ctrl
}

/// Non-zero with bit 7 set in every lane whose byte is `< 0x20` or `== 0x7F` (row ground stop).
#[inline(always)]
const fn row_stop_mask(w: u64) -> u64 {
    has_ctrl_byte(w) | has_zero_byte(w ^ 0x7F7F_7F7F_7F7F_7F7F)
}

/// Length of the leading contiguous run of printable ASCII bytes (`0x20..=0x7E`).
#[inline]
pub(crate) fn count_printable_ascii(bytes: &[u8]) -> usize {
    let mut offset = 0usize;
    let (chunks16, rem16) = bytes.as_chunks::<16>();
    for chunk in chunks16 {
        let Some((&a0, rest8)) = chunk.split_first_chunk::<8>() else { continue };
        let Some(&a1) = rest8.first_chunk::<8>() else { continue };
        let m0 = non_printable_ascii_mask(u64::from_le_bytes(a0));
        let m1 = non_printable_ascii_mask(u64::from_le_bytes(a1));
        if (m0 | m1) != 0 {
            if m0 != 0 {
                let idx = usize::try_from(m0.trailing_zeros() >> 3).unwrap_or(0);
                return offset.saturating_add(idx);
            }
            let idx = usize::try_from(m1.trailing_zeros() >> 3).unwrap_or(0);
            return offset.saturating_add(8).saturating_add(idx);
        }
        offset = offset.saturating_add(16);
    }
    let (chunks8, rem8) = rem16.as_chunks::<8>();
    for &arr in chunks8 {
        let mask = non_printable_ascii_mask(u64::from_le_bytes(arr));
        if mask != 0 {
            let idx = usize::try_from(mask.trailing_zeros() >> 3).unwrap_or(0);
            return offset.saturating_add(idx);
        }
        offset = offset.saturating_add(8);
    }
    for &byte in rem8 {
        if !(0x20..=0x7E).contains(&byte) {
            break;
        }
        offset = offset.saturating_add(1);
    }
    offset
}

/// Length of the leading contiguous run of bytes in `0x20..=0x7E | 0x80..=0xFF` (not `< 0x20` or `0x7F`).
#[inline]
pub(crate) fn count_row_ground_bytes(bytes: &[u8]) -> usize {
    let mut offset = 0usize;
    let (chunks8, rem8) = bytes.as_chunks::<8>();
    for &arr in chunks8 {
        let mask = row_stop_mask(u64::from_le_bytes(arr));
        if mask != 0 {
            let idx = usize::try_from(mask.trailing_zeros() >> 3).unwrap_or(0);
            return offset.saturating_add(idx);
        }
        offset = offset.saturating_add(8);
    }
    for &byte in rem8 {
        if byte < 0x20 || byte == 0x7F {
            break;
        }
        offset = offset.saturating_add(1);
    }
    offset
}

#[inline(always)]
const fn osc_stop_mask(w: u64) -> u64 {
    has_zero_byte(w ^ 0x0707_0707_0707_0707)
        | has_zero_byte(w ^ 0x1818_1818_1818_1818)
        | has_zero_byte(w ^ 0x1A1A_1A1A_1A1A_1A1A)
        | has_zero_byte(w ^ 0x1B1B_1B1B_1B1B_1B1B)
}

/// Index of the first byte that ends or aborts an OSC payload (`BEL`, `CAN`, `SUB`, `ESC`).
#[inline]
pub(super) fn find_osc_stop(bytes: &[u8]) -> Option<usize> {
    let mut offset = 0usize;
    let (chunks16, rem16) = bytes.as_chunks::<16>();
    for chunk in chunks16 {
        let Some((&a0, rest8)) = chunk.split_first_chunk::<8>() else { continue };
        let Some(&a1) = rest8.first_chunk::<8>() else { continue };
        let w0 = u64::from_le_bytes(a0);
        let w1 = u64::from_le_bytes(a1);
        if (has_ctrl_byte(w0) | has_ctrl_byte(w1)) != 0 {
            let m0 = osc_stop_mask(w0);
            if m0 != 0 {
                let idx = usize::try_from(m0.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(idx));
            }
            let m1 = osc_stop_mask(w1);
            if m1 != 0 {
                let idx = usize::try_from(m1.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(8).saturating_add(idx));
            }
        }
        offset = offset.saturating_add(16);
    }
    let (chunks8, rem8) = rem16.as_chunks::<8>();
    for &arr in chunks8 {
        let w = u64::from_le_bytes(arr);
        if has_ctrl_byte(w) != 0 {
            let mask = osc_stop_mask(w);
            if mask != 0 {
                let idx = usize::try_from(mask.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(idx));
            }
        }
        offset = offset.saturating_add(8);
    }
    for &byte in rem8 {
        if matches!(byte, 0x07 | 0x18 | 0x1A | 0x1B) {
            return Some(offset);
        }
        offset = offset.saturating_add(1);
    }
    None
}

#[inline(always)]
const fn other_string_stop_mask(w: u64) -> u64 {
    has_zero_byte(w ^ 0x1818_1818_1818_1818)
        | has_zero_byte(w ^ 0x1A1A_1A1A_1A1A_1A1A)
        | has_zero_byte(w ^ 0x1B1B_1B1B_1B1B_1B1B)
        | (w & SWAR_HIGH)
}

/// Index of the first byte that may end or abort a non-OSC string (`CAN`, `SUB`, `ESC`, or high byte).
#[inline]
pub(super) fn find_other_string_stop(bytes: &[u8]) -> Option<usize> {
    let mut offset = 0usize;
    let (chunks16, rem16) = bytes.as_chunks::<16>();
    for chunk in chunks16 {
        let Some((&a0, rest8)) = chunk.split_first_chunk::<8>() else { continue };
        let Some(&a1) = rest8.first_chunk::<8>() else { continue };
        let w0 = u64::from_le_bytes(a0);
        let w1 = u64::from_le_bytes(a1);
        let f0 = (w0 & SWAR_HIGH) | has_ctrl_byte(w0);
        let f1 = (w1 & SWAR_HIGH) | has_ctrl_byte(w1);
        if (f0 | f1) != 0 {
            let m0 = other_string_stop_mask(w0);
            if m0 != 0 {
                let idx = usize::try_from(m0.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(idx));
            }
            let m1 = other_string_stop_mask(w1);
            if m1 != 0 {
                let idx = usize::try_from(m1.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(8).saturating_add(idx));
            }
        }
        offset = offset.saturating_add(16);
    }
    let (chunks8, rem8) = rem16.as_chunks::<8>();
    for &arr in chunks8 {
        let w = u64::from_le_bytes(arr);
        if ((w & SWAR_HIGH) | has_ctrl_byte(w)) != 0 {
            let mask = other_string_stop_mask(w);
            if mask != 0 {
                let idx = usize::try_from(mask.trailing_zeros() >> 3).unwrap_or(0);
                return Some(offset.saturating_add(idx));
            }
        }
        offset = offset.saturating_add(8);
    }
    for &byte in rem8 {
        if matches!(byte, 0x18 | 0x1A | 0x1B | 0x80..=0xFF) {
            return Some(offset);
        }
        offset = offset.saturating_add(1);
    }
    None
}

pub(super) fn classify_control_sequence(
    parameters: &[u8],
    overflowed: bool,
    final_byte: u8,
) -> OutputSignal {
    // SGR only repaints existing cells, which is how shells colour the line
    // they are echoing. Treating it as disruptive would withdraw a correct
    // prediction on every syntax-highlighted keystroke.
    if final_byte == b'm' {
        return OutputSignal::Ignorable;
    }
    // The halves of a line editor erasing one character. Only the counts that
    // mean one cell qualify; anything wider is a redraw. An overflowed list
    // holds the capped bytes, so it never matches.
    let default_or_one = parameters.is_empty() || parameters == b"1";
    let default_or_zero = parameters.is_empty() || parameters == b"0";
    match final_byte {
        b'D' if default_or_one => return OutputSignal::CursorLeft,
        b'D' if !overflowed
            && parameters.len() <= 3
            && parameters.iter().all(u8::is_ascii_digit) =>
        {
            let count = parameters.iter().fold(0usize, |count, digit| {
                count.wrapping_mul(10).wrapping_add(usize::from(digit.wrapping_sub(b'0')))
            });
            return if count <= 1 {
                OutputSignal::CursorLeft
            } else {
                OutputSignal::CursorLeftBy(count)
            };
        }
        b'P' if default_or_one => return OutputSignal::ClearAtCursor,
        b'K' if default_or_zero => return OutputSignal::ClearAtCursor,
        _ => {}
    }
    if final_byte != b'h' && final_byte != b'l' {
        return OutputSignal::Disruptive;
    }
    // A truncated parameter list could spuriously match a mode below, and no
    // alternate-screen form is anywhere near the cap.
    if overflowed {
        return OutputSignal::Disruptive;
    }
    // 1049 is the modern alternate screen; 47 and 1047 are the older forms
    // still emitted by some remotes.
    if let Some(modes) = parameters.strip_prefix(b"?") {
        let switches_screen = modes
            .split(|&byte| byte == b';')
            .any(|mode| [b"1049".as_slice(), b"47", b"1047"].contains(&mode));
        if switches_screen {
            return OutputSignal::AlternateScreen(final_byte == b'h');
        }
    }
    // Any other private mode change (bracketed paste, mouse reporting,
    // application cursor keys) means the remote is switching input
    // conventions, so stop predicting what its echo will look like.
    OutputSignal::Disruptive
}
