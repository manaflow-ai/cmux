//! A child's stderr cut into lines as it writes them (`ProcessRunner`'s
//! `stderrLine`): bytes in, whole lines out; a line longer than the bound is
//! cut there. The app reads the child's file and hands the bytes over.

/// Longest line kept (progress lines are short).
pub const MAX_LINE: usize = 64 * 1024;

#[derive(Debug, Default)]
pub struct Lines {
    pending: Vec<u8>,
    done: bool,
}

/// Safe 8-byte SWAR scan for `needle` in `bytes`.
#[inline]
pub(crate) fn find_byte(bytes: &[u8], needle: u8) -> Option<usize> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let splat = u64::from_ne_bytes([needle; 8]);
    let mut offset = 0usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let word = u64::from_ne_bytes([
            *chunk.first()?,
            *chunk.get(1)?,
            *chunk.get(2)?,
            *chunk.get(3)?,
            *chunk.get(4)?,
            *chunk.get(5)?,
            *chunk.get(6)?,
            *chunk.get(7)?,
        ]);
        let x = word ^ splat;
        if x.wrapping_sub(LO) & !x & HI != 0 {
            let rel = chunk.iter().position(|&b| b == needle)?;
            return Some(offset.saturating_add(rel));
        }
        offset = offset.saturating_add(8);
    }
    chunks.remainder().iter().position(|&b| b == needle).map(|rel| offset.saturating_add(rel))
}

impl Lines {
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds bytes and returns every line they complete (lossy UTF-8).
    pub fn push(&mut self, bytes: &[u8]) -> Vec<String> {
        if self.done || bytes.is_empty() {
            return Vec::new();
        }
        let mut lines = Vec::new();
        let mut rest = bytes;
        while let Some(nl) = find_byte(rest, b'\n') {
            let chunk = rest.get(..nl).unwrap_or_default();
            if self.pending.is_empty() {
                let bounded = chunk.get(..chunk.len().min(MAX_LINE)).unwrap_or(chunk);
                lines.push(String::from_utf8_lossy(bounded).into_owned());
            } else {
                let room = MAX_LINE.saturating_sub(self.pending.len());
                if room > 0 {
                    let take = chunk.len().min(room);
                    if let Some(slice) = chunk.get(..take) {
                        self.pending.extend_from_slice(slice);
                    }
                }
                lines.push(String::from_utf8_lossy(&self.pending).into_owned());
                self.pending.clear();
            }
            rest = rest.get(nl.saturating_add(1)..).unwrap_or_default();
        }
        if !rest.is_empty() {
            let room = MAX_LINE.saturating_sub(self.pending.len());
            if room > 0 {
                let take = rest.len().min(room);
                if let Some(slice) = rest.get(..take) {
                    self.pending.extend_from_slice(slice);
                }
            }
        }
        lines
    }

    /// The child exited: the last line with no newline, if any. Nothing is
    /// taken after it.
    pub fn finish(&mut self) -> Vec<String> {
        if self.done {
            return Vec::new();
        }
        self.done = true;
        let last = std::mem::take(&mut self.pending);
        if last.is_empty() { Vec::new() } else { vec![String::from_utf8_lossy(&last).into_owned()] }
    }
}
