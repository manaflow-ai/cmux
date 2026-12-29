use std::fmt::Write;

/// Maximum UTF-8 byte length of one untrusted field in terminal diagnostics.
pub(crate) const DIAGNOSTIC_FIELD_MAX_BYTES: usize = 256;

/// Make an untrusted protocol field safe for one terminal output line.
///
/// Control characters are rendered as visible escapes. The result is bounded
/// by UTF-8 bytes and ends with an ellipsis when text was omitted. Protocol
/// validation stays at the wire boundary; this function changes display only.
pub(crate) fn terminal_text(value: &str) -> String {
    terminal_text_with_limit(value, DIAGNOSTIC_FIELD_MAX_BYTES)
}

#[inline]
fn is_plain_ascii(value: &str) -> bool {
    value.bytes().all(|b| (0x20..=0x7e).contains(&b))
}

fn terminal_text_with_limit(value: &str, max_bytes: usize) -> String {
    const ELLIPSIS: &str = "…";
    if is_plain_ascii(value) {
        if value.len() <= max_bytes {
            return value.to_owned();
        }
        let keep = max_bytes.saturating_sub(ELLIPSIS.len());
        let mut out = String::with_capacity(max_bytes);
        if ELLIPSIS.len() <= max_bytes {
            if let Some(prefix) = value.get(..keep) {
                out.push_str(prefix);
            }
            out.push_str(ELLIPSIS);
        }
        return out;
    }

    let mut output = String::with_capacity(value.len().min(max_bytes));
    let mut cut_len = 0_usize;
    let mut truncated = false;
    let mut scratch = String::with_capacity(12);

    for character in value.chars() {
        let piece: &str = match character {
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            '\u{2028}'
            | '\u{2029}'
            | '\u{061c}'
            | '\u{200e}'
            | '\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2066}'..='\u{2069}' => {
                scratch.clear();
                let _ = write!(&mut scratch, "\\u{{{:X}}}", character as u32);
                scratch.as_str()
            }
            c if c.is_control() => {
                scratch.clear();
                let _ = write!(&mut scratch, "\\u{{{:X}}}", c as u32);
                scratch.as_str()
            }
            c => {
                scratch.clear();
                scratch.push(c);
                scratch.as_str()
            }
        };
        if output.len().saturating_add(piece.len()) > max_bytes {
            truncated = true;
            break;
        }
        output.push_str(piece);
        if output.len().saturating_add(ELLIPSIS.len()) <= max_bytes {
            cut_len = output.len();
        }
    }

    if truncated {
        output.truncate(cut_len);
        if ELLIPSIS.len() <= max_bytes {
            output.push_str(ELLIPSIS);
        }
    }

    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_control_and_bidi_characters_without_changing_plain_text() {
        assert_eq!(terminal_text("plain-value_123"), "plain-value_123");
        assert_eq!(
            terminal_text("line1\nline2\r\t\x1b[31mred\x1b[0m\u{202e}"),
            "line1\\nline2\\r\\t\\u{1B}[31mred\\u{1B}[0m\\u{202E}"
        );
    }

    #[test]
    fn truncates_on_escape_unit_boundaries_within_byte_limit() {
        let output = terminal_text_with_limit("abc\x1bdef", 8);
        assert_eq!(output, "abc…");
        assert!(output.len() <= 8);

        let exact = terminal_text_with_limit("ééé", 6);
        assert_eq!(exact, "ééé");

        let clipped = terminal_text_with_limit("éééé", 6);
        assert_eq!(clipped, "é…");
        assert!(clipped.len() <= 6);
    }
}
