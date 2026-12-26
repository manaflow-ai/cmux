//! The byte classes and block searches the output scans jump with
//! (`terminal_metadata`): each finds the next byte that can move a scanner,
//! so the bytes before it are skipped at once.

/// A byte that moves the collector in an ignored or discarded string body
/// (`OscCollector::ignored_body_bel`): CAN, SUB, ESC, C1 ST, and BEL when
/// `bel`. Every other byte moves only the UTF-8 fields there. A C1 ST that
/// is a UTF-8 continuation is told apart only after the scan stops on it.
pub(super) fn is_ignored_body_stop(byte: u8, bel: bool) -> bool {
    (byte == 0x1b) | (byte == 0x18) | (byte == 0x1a) | (byte == 0x9c) | (bel & (byte == 0x07))
}

pub(super) fn utf8_sequence_bounds(byte: u8) -> (u8, u8, u8) {
    match byte {
        0xc2..=0xdf => (1, 0x80, 0xbf),
        0xe0 => (2, 0xa0, 0xbf),
        0xe1..=0xec | 0xee..=0xef => (2, 0x80, 0xbf),
        0xed => (2, 0x80, 0x9f),
        0xf0 => (3, 0x90, 0xbf),
        0xf1..=0xf3 => (3, 0x80, 0xbf),
        0xf4 => (3, 0x80, 0x8f),
        _ => (0, 0, 0),
    }
}

/// Length of the complete, valid UTF-8 multibyte code point at the start of
/// `bytes` (the bounds `utf8_sequence_bounds` gives its lead byte), or 0.
pub(super) fn utf8_code_point_len(bytes: &[u8]) -> usize {
    let Some(&lead) = bytes.first() else { return 0 };
    let (continuations, min, max) = utf8_sequence_bounds(lead);
    let len = usize::from(continuations).saturating_add(1);
    let Some(tail) = bytes.get(1..len) else { return 0 };
    let mut tail = tail.iter();
    match tail.next() {
        Some(second) if (min..=max).contains(second) => {}
        _ => return 0,
    }
    if tail.all(|byte| (0x80..=0xbf).contains(byte)) { len } else { 0 }
}

/// Index of the first ESC or byte >= 0x80 in `bytes`, or its length. Whole
/// 16-byte blocks are tested with a branch-free fold the compiler vectorizes.
pub(super) fn find_esc_or_high(bytes: &[u8]) -> usize {
    find_first(bytes, |byte| (byte == 0x1b) | (byte >= 0x80))
}

/// Index of the first byte of `bytes` that `is_stop` takes, or its length.
/// Whole 16-byte blocks are tested with a branch-free fold the compiler
/// vectorizes.
#[inline(always)]
pub(super) fn find_first(bytes: &[u8], is_stop: impl Fn(u8) -> bool) -> usize {
    const BLOCK: usize = 16;
    let mut skipped = 0usize;
    for block in bytes.chunks_exact(BLOCK) {
        if block.iter().fold(false, |found, &byte| found | is_stop(byte)) {
            break;
        }
        skipped = skipped.saturating_add(BLOCK);
    }
    let rest = bytes.get(skipped..).unwrap_or_default();
    skipped.saturating_add(rest.iter().position(|&byte| is_stop(byte)).unwrap_or(rest.len()))
}

/// A byte that moves the OSC collector or the title tracker when both are on
/// the ground: an ESC, or a C1 control that opens a string (DCS, SOS, OSC,
/// PM, APC). A UTF-8 continuation byte with one of those values is told
/// apart only after the scan stops on it.
pub(super) fn is_scan_stop(byte: u8) -> bool {
    (byte == 0x1b) | (byte == 0x90) | (byte == 0x98) | (byte.wrapping_sub(0x9d) < 3)
}

/// Index of the first [scan stop](is_scan_stop) in `bytes`, or its length.
/// Whole 16-byte blocks are tested with a branch-free fold the compiler
/// vectorizes.
pub(super) fn find_scan_stop(bytes: &[u8]) -> usize {
    find_first(bytes, is_scan_stop)
}
