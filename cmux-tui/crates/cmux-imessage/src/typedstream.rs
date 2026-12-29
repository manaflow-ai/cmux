//! Text out of `message.attributedBody`.
//!
//! Since macOS Ventura most messages keep `message.text` empty and store the text only in
//! `attributedBody`, an `NSAttributedString` archived with `NSArchiver` (the legacy "typedstream"
//! format). The string is the first object after the `NSString` class name: a `+` (C string type
//! tag), then a typedstream integer length, then that many UTF-8 bytes. Typedstream integers are a
//! single signed byte, or `0x81` followed by a little-endian `i16`, or `0x82` followed by a
//! little-endian `i32`.

use std::borrow::Cow;

const CLASS_NAME: &[u8] = b"NSString";
const CLASS_WORD: u64 = u64::from_ne_bytes(*b"NSString");
const SWAR_LO: u64 = 0x0101_0101_0101_0101;
const SWAR_HI: u64 = 0x8080_8080_8080_8080;
const SWAR_N: u64 = SWAR_LO * (b'N' as u64);
/// How far past the class name the `+` tag may sit (class version and reference bytes).
const TAG_WINDOW: usize = 16;

/// The plain text of an `attributedBody` blob, or `None` when it holds no string this decoder
/// can read. Never panics on malformed input.
pub fn decode_attributed_body(blob: &[u8]) -> Option<String> {
    decode_attributed_body_cow(blob).map(Cow::into_owned)
}

/// Borrowed view of an `attributedBody` blob's UTF-8 text (allocating only when invalid UTF-8
/// requires lossy replacement).
pub(crate) fn decode_attributed_body_cow(blob: &[u8]) -> Option<Cow<'_, str>> {
    let bytes = decode_attributed_body_bytes(blob)?;
    if bytes.is_empty() {
        return None;
    }
    Some(String::from_utf8_lossy(bytes))
}

fn decode_attributed_body_bytes(blob: &[u8]) -> Option<&[u8]> {
    let class_at = find_class_name(blob)?;
    let after_class = class_at.checked_add(CLASS_NAME.len())?;
    let window_end = blob.len().min(after_class.saturating_add(TAG_WINDOW));
    let tag_offset = blob.get(after_class..window_end)?.iter().position(|&b| b == b'+')?;
    let mut cursor = after_class.checked_add(tag_offset)?.checked_add(1)?;
    let length = read_integer(blob, &mut cursor)?;
    let length = usize::try_from(length).ok()?;
    let end = cursor.checked_add(length)?;
    blob.get(cursor..end)
}

fn read_integer(blob: &[u8], cursor: &mut usize) -> Option<i64> {
    let head = *blob.get(*cursor)?;
    *cursor = cursor.checked_add(1)?;
    match head {
        0x81 => {
            let end = cursor.checked_add(2)?;
            let bytes: [u8; 2] = blob.get(*cursor..end)?.try_into().ok()?;
            *cursor = end;
            Some(i64::from(u16::from_le_bytes(bytes)))
        }
        0x82 => {
            let end = cursor.checked_add(4)?;
            let bytes: [u8; 4] = blob.get(*cursor..end)?.try_into().ok()?;
            *cursor = end;
            Some(i64::from(u32::from_le_bytes(bytes)))
        }
        byte => Some(i64::from(byte as i8)).filter(|value| *value >= 0),
    }
}

#[inline]
fn matches_class_at(haystack: &[u8], pos: usize) -> bool {
    let Some(end) = pos.checked_add(CLASS_NAME.len()) else { return false };
    let Some(slice) = haystack.get(pos..end) else { return false };
    let Ok(arr) = <[u8; 8]>::try_from(slice) else { return false };
    u64::from_ne_bytes(arr) == CLASS_WORD
}

/// 8-byte SWAR scan for `b"NSString"`: inspects 8 bytes per step for `b'N'` and verifies hits
/// with a single native-endian `u64` compare.
fn find_class_name(haystack: &[u8]) -> Option<usize> {
    let limit = haystack.len().checked_sub(CLASS_NAME.len())?.checked_add(1)?;
    let mut base = 0usize;
    if let Some(prefix) = haystack.get(..limit) {
        let mut chunks = prefix.chunks_exact(8);
        for chunk in &mut chunks {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            let word = u64::from_ne_bytes(arr);
            let x = word ^ SWAR_N;
            let mut mask = x.wrapping_sub(SWAR_LO) & !x & SWAR_HI;
            while mask != 0 {
                #[cfg(target_endian = "little")]
                let lane = (mask.trailing_zeros() >> 3) as usize;
                #[cfg(target_endian = "big")]
                let lane = (mask.leading_zeros() >> 3) as usize;
                let pos = base.saturating_add(lane);
                if matches_class_at(haystack, pos) {
                    return Some(pos);
                }
                #[cfg(target_endian = "little")]
                {
                    mask &= mask.wrapping_sub(1);
                }
                #[cfg(target_endian = "big")]
                {
                    mask &= !(0x80u64 << (56usize.saturating_sub(lane.saturating_mul(8))));
                }
            }
            base = base.saturating_add(8);
        }
        for (i, &b) in chunks.remainder().iter().enumerate() {
            if b == b'N' {
                let pos = base.saturating_add(i);
                if matches_class_at(haystack, pos) {
                    return Some(pos);
                }
            }
        }
    }
    None
}
