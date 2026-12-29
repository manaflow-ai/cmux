//! `MobileHostPairedDevices.acpmuxRecordName`: the acpmux pairing name of a phone's own credential.

/// `phone-` and the phone's id lowercased, keeping only ASCII letters, digits and `-`, at most 74 of them.
///
/// Swift filters by `Character` (grapheme), so an ASCII letter carrying a combining mark (`e\u{301}`)
/// is not ASCII there and is dropped; this does the same for the marks a grapheme joins.
pub fn acpmux_record_name(id: &str) -> String {
    let mut name = String::with_capacity(6usize.saturating_add(id.len().min(74)));
    name.push_str("phone-");
    let mut kept = 0usize;
    if id.is_ascii() {
        for &byte in id.as_bytes() {
            if kept == 74 {
                break;
            }
            if byte.is_ascii_alphanumeric() || byte == b'-' {
                name.push(char::from(byte.to_ascii_lowercase()));
                kept = kept.saturating_add(1);
            }
        }
        return name;
    }

    let mut chars = id.chars().flat_map(char::to_lowercase).peekable();
    while let Some(ch) = chars.next() {
        if kept == 74 {
            break;
        }
        let joined = chars.peek().is_some_and(|&next| extends_grapheme(next));
        if (ch.is_ascii_alphanumeric() || ch == '-') && !joined {
            name.push(ch);
            kept = kept.saturating_add(1);
        }
    }
    name
}

/// A character that joins the one before it into one grapheme (combining marks, joiners, selectors).
fn extends_grapheme(ch: char) -> bool {
    matches!(
        ch as u32,
        0x0300..=0x036F
            | 0x1AB0..=0x1AFF
            | 0x1DC0..=0x1DFF
            | 0x200C..=0x200D
            | 0x20D0..=0x20FF
            | 0xFE00..=0xFE0F
            | 0xFE20..=0xFE2F
            | 0xE0100..=0xE01EF
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ascii_and_unicode_grapheme_filtering_and_74_char_cap() {
        assert_eq!(acpmux_record_name("ABC-123_xyz"), "phone-abc-123xyz");
        // Combining acute accent drops the preceding ASCII `e` just like Swift Character filtering.
        assert_eq!(acpmux_record_name("cafe\u{0301}-01"), "phone-caf-01");
        // Kelvin sign lowercases to ASCII `k`.
        assert_eq!(acpmux_record_name("\u{212A}ey"), "phone-key");
        let long = "A".repeat(100);
        let rec = acpmux_record_name(&long);
        assert_eq!(rec.len(), 6 + 74);
        assert!(rec.starts_with("phone-aaaa"));
    }
}
