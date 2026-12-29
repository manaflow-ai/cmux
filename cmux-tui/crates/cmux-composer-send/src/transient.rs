//! Zero-allocation single-pass ASCII case-insensitive marker matching for transient prompt
//! refusals.

const MARKERS: [&str; 13] = [
    "busy",
    "unproven",
    "starting",
    "not_ready",
    "notready",
    "restarting",
    "unavailable",
    "loading",
    "timed_out",
    "timeout",
    "not_connected",
    "draining",
    "retry",
];

#[inline]
const fn pair(a: u8, b: u8) -> u16 {
    u16::from_le_bytes([a, b])
}

const BU: u16 = pair(b'b', b'u');
const DR: u16 = pair(b'd', b'r');
const LO: u16 = pair(b'l', b'o');
const NO: u16 = pair(b'n', b'o');
const RE: u16 = pair(b'r', b'e');
const ST: u16 = pair(b's', b't');
const TI: u16 = pair(b't', b'i');
const UN: u16 = pair(b'u', b'n');

#[inline]
fn rest_matches(bytes: &[u8], idx: usize, suffix: &[u8]) -> bool {
    let start = idx.saturating_add(2);
    let end = start.saturating_add(suffix.len());
    bytes.get(start..end).is_some_and(|slice| slice.eq_ignore_ascii_case(suffix))
}

/// Returns `true` iff `text` contains any of [`MARKERS`] case-insensitively.
/// Pure ASCII inputs take a single-pass zero-allocation bigram scan; non-ASCII inputs fall back to
/// `to_lowercase()` only if no ASCII marker matched during the scan.
pub(crate) fn contains_transient_marker(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut saw_non_ascii = false;
    for (idx, win) in bytes.windows(2).enumerate() {
        let [b0, b1] = *win else { continue };
        if (b0 | b1) >= 0x80 {
            saw_non_ascii = true;
            continue;
        }
        let matched = match pair(b0 | 0x20, b1 | 0x20) {
            BU => rest_matches(bytes, idx, b"sy"),
            DR => rest_matches(bytes, idx, b"aining"),
            LO => rest_matches(bytes, idx, b"ading"),
            NO => {
                rest_matches(bytes, idx, b"t_ready")
                    || rest_matches(bytes, idx, b"tready")
                    || rest_matches(bytes, idx, b"t_connected")
            }
            RE => rest_matches(bytes, idx, b"starting") || rest_matches(bytes, idx, b"try"),
            ST => rest_matches(bytes, idx, b"arting"),
            TI => rest_matches(bytes, idx, b"med_out") || rest_matches(bytes, idx, b"meout"),
            UN => rest_matches(bytes, idx, b"proven") || rest_matches(bytes, idx, b"available"),
            _ => false,
        };
        if matched {
            return true;
        }
    }
    if saw_non_ascii || bytes.last().is_some_and(|&b| b >= 0x80) {
        let lower = text.to_lowercase();
        return MARKERS.iter().any(|marker| lower.contains(marker));
    }
    false
}
