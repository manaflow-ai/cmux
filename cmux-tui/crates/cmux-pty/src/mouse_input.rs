//! Classify mouse reports that may be dropped as a whole under input pressure.

/// Whether `payload` is nothing but mouse wheel and motion reports, in the
/// SGR (and SGR pixel), URXVT or X10 encoding.
#[inline]
pub fn is_lossy_mouse_input(payload: &[u8]) -> bool {
    let mut rest = payload;
    while !rest.is_empty() {
        let Some((button, len)) = mouse_report(rest) else {
            return false;
        };
        if !is_lossy_button(button) {
            return false;
        }
        // A report is never empty; a zero or out-of-range length would
        // loop forever or overrun, so it ends the scan.
        match rest.get(len..) {
            Some(next) if len > 0 => rest = next,
            _ => return false,
        }
    }
    !payload.is_empty()
}

/// The mouse report at the start of `bytes`: its button code and length.
fn mouse_report(bytes: &[u8]) -> Option<(u32, usize)> {
    let body = bytes.strip_prefix(b"\x1b[")?;
    // SGR: CSI < code ; x ; y M (press) or m (release).
    if let Some(sgr) = body.strip_prefix(b"<") {
        let ([code, _, _], end) = numeric_fields(sgr, b"Mm")?;
        return Some((code, 3 + end + 1));
    }
    // X10: CSI M and the code, x and y, each plus 32, as single bytes.
    if let Some(x10) = body.strip_prefix(b"M") {
        let code = *x10.get(..3)?.first()?;
        return Some((u32::from(code).checked_sub(32)?, 6));
    }
    // URXVT: CSI code ; x ; y M, the code plus 32.
    let ([code, _, _], end) = numeric_fields(body, b"M")?;
    Some((code.checked_sub(32)?, 2 + end + 1))
}

/// Three `;`-separated decimal fields ending in one of `finals`: the fields
/// and the final byte's index.
fn numeric_fields(bytes: &[u8], finals: &[u8]) -> Option<([u32; 3], usize)> {
    let end = bytes.iter().position(|byte| !(byte.is_ascii_digit() || *byte == b';'))?;
    if !finals.contains(bytes.get(end)?) {
        return None;
    }
    let mut fields = [0; 3];
    let mut parts = bytes.get(..end)?.split(|byte| *byte == b';');
    for field in &mut fields {
        let part = parts.next().filter(|part| (1..=5).contains(&part.len()))?;
        *field = std::str::from_utf8(part).ok()?.parse().ok()?;
    }
    parts.next().is_none().then_some((fields, end))
}

/// Wheel (buttons 4 to 7, bit 64) and motion (bit 32) codes, with any
/// modifier; never buttons 8 to 11 (bit 128), whose presses must arrive.
fn is_lossy_button(code: u32) -> bool {
    code & 128 == 0 && code & (64 | 32) != 0
}

#[cfg(test)]
#[path = "mouse_input_tests.rs"]
mod tests;
