//! Kitty graphics control data and chunked direct-transmission writer.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;

use crate::CHUNK_BASE64_BYTES;

/// Raw bytes that base64-encode to [`CHUNK_BASE64_BYTES`]. A multiple of 3, so
/// non-final chunks carry no `=` padding and the terminal sees chunks that
/// concatenate to one valid encoding.
const CHUNK_RAW_BYTES: usize = CHUNK_BASE64_BYTES / 4 * 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Medium {
    Direct,
    File,
    TempFile,
    SharedMemory,
    /// A medium this rewriter does not know; passed through.
    Unknown,
}

/// Parsed control data. Keys are the single bytes the protocol defines.
/// Validated in one pass without heap allocation; duplicate keys use the last
/// occurrence.
pub(crate) struct Control<'a> {
    raw: &'a [u8],
    medium_val: Option<&'a [u8]>,
    action_val: Option<&'a [u8]>,
    more_val: Option<&'a [u8]>,
    quiet_val: Option<&'a [u8]>,
    offset_val: Option<&'a [u8]>,
    size_val: Option<&'a [u8]>,
}

impl<'a> Control<'a> {
    /// `None` when any pair is not `k=v` with a one-byte key.
    pub(crate) fn parse(control: &'a [u8]) -> Option<Self> {
        let mut parsed = Self {
            raw: control,
            medium_val: None,
            action_val: None,
            more_val: None,
            quiet_val: None,
            offset_val: None,
            size_val: None,
        };
        if control.is_empty() {
            return Some(parsed);
        }
        for pair in control.split(|&byte| byte == b',') {
            match pair {
                [key, b'=', value @ ..] => match key {
                    b't' => parsed.medium_val = Some(value),
                    b'a' => parsed.action_val = Some(value),
                    b'm' => parsed.more_val = Some(value),
                    b'q' => parsed.quiet_val = Some(value),
                    b'O' => parsed.offset_val = Some(value),
                    b'S' => parsed.size_val = Some(value),
                    _ => {}
                },
                _ => return None,
            }
        }
        Some(parsed)
    }

    pub(crate) fn medium(&self) -> Medium {
        match self.medium_val {
            None | Some(b"d") => Medium::Direct,
            Some(b"f") => Medium::File,
            Some(b"t") => Medium::TempFile,
            Some(b"s") => Medium::SharedMemory,
            Some(_) => Medium::Unknown,
        }
    }

    /// An unsigned integer key (`O` or `S`); absent is 0, malformed is `None`.
    pub(crate) fn number(&self, key: u8) -> Option<u64> {
        let digits = match key {
            b'O' => self.offset_val,
            b'S' => self.size_val,
            _ => None,
        };
        parse_u64_digits(digits)
    }

    /// Whether this command transmits image or frame data, so a direct one
    /// opens or continues a chunked load (`a` absent means `t`).
    pub(crate) fn transmits(&self) -> bool {
        matches!(self.action_val, None | Some(b"t" | b"T" | b"f" | b"q"))
    }

    /// Whether a direct command leaves a chunked load open (`m=1`).
    pub(crate) fn more_chunks(&self) -> bool {
        self.more_val == Some(b"1")
    }
}

#[inline]
fn parse_u64_digits(digits: Option<&[u8]>) -> Option<u64> {
    let Some(bytes) = digits else { return Some(0) };
    if bytes.is_empty() {
        return None;
    }
    let mut acc = 0u64;
    for &byte in bytes {
        let digit = byte.checked_sub(b'0')?;
        if digit > 9 {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(u64::from(digit))?;
    }
    Some(acc)
}

/// Appends the direct transmission of `data` that replaces a file-medium
/// command with this control data. The caller already wrote the first
/// `ESC _ G`; every later chunk carries its own.
pub(crate) fn write_direct(out: &mut Vec<u8>, control: &Control<'_>, data: &[u8]) {
    let quiet = control.quiet_val;
    let num_chunks = data.len().div_ceil(CHUNK_RAW_BYTES).max(1);
    let extra_chunks = num_chunks.saturating_sub(1);
    // Subsequent chunk header/trailer: `\x1b_G` (3) + optional `q=<v>,` + `m=X;` (4) + `\x1b\\` (2).
    let quiet_extra = quiet.map_or(0, |q| q.len().saturating_add(3));
    let per_extra = 9usize.saturating_add(quiet_extra);
    let first_overhead = control.raw.len().saturating_add(7);
    let b64_total = data.len().div_ceil(3).saturating_mul(4);
    out.reserve(
        first_overhead
            .saturating_add(b64_total)
            .saturating_add(extra_chunks.saturating_mul(per_extra)),
    );

    let mut chunks = data.chunks(CHUNK_RAW_BYTES).peekable();
    let mut first = true;
    loop {
        let chunk = chunks.next().unwrap_or(&[]);
        let last = chunks.peek().is_none();
        if !first {
            out.extend_from_slice(b"\x1b_G");
        }
        let mut keys_written = false;
        if first {
            if !control.raw.is_empty() {
                for pair in control.raw.split(|&byte| byte == b',') {
                    // The medium, its size and offset describe the file; `m`
                    // belongs to the chunking written here.
                    if let Some(&key) = pair.first()
                        && matches!(key, b't' | b'S' | b'O' | b'm')
                    {
                        continue;
                    }
                    if keys_written {
                        out.push(b',');
                    }
                    out.extend_from_slice(pair);
                    keys_written = true;
                }
            }
        } else if let Some(quiet) = quiet {
            out.extend_from_slice(b"q=");
            out.extend_from_slice(quiet);
            keys_written = true;
        }
        // A single chunk needs no `m`; a chunked load marks every chunk.
        if !(first && last) {
            if keys_written {
                out.push(b',');
            }
            out.extend_from_slice(if last { b"m=0" } else { b"m=1" });
        }
        out.push(b';');
        if !chunk.is_empty() {
            let start = out.len();
            let b64_len = chunk.len().div_ceil(3).saturating_mul(4);
            out.resize(start.saturating_add(b64_len), 0);
            if let Some(target) = out.get_mut(start..) {
                let written = STANDARD.encode_slice(chunk, target).unwrap_or(0);
                out.truncate(start.saturating_add(written));
            }
        }
        out.extend_from_slice(b"\x1b\\");
        first = false;
        if last {
            break;
        }
    }
}

/// Closes a direct chunked load another command interrupts: Kitty abandons
/// it (ghostty-org/ghostty#14811), and a rewritten command is direct, so the
/// terminal would otherwise take its first chunk as the next piece of that
/// load. The empty final chunk ends the load quietly.
pub(crate) const CLOSE_OPEN_LOAD: &[u8] = b"m=0,q=2;\x1b\\\x1b_G";
