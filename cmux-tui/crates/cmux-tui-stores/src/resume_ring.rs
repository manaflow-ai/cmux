//! A bounded ring of the bytes a terminal's attach stream carried, keyed by
//! the stream's monotonic byte offset (`terminal-resume-v1`).
//!
//! A viewer that lost its link and reattaches with the last `offset` it read
//! gets exactly the bytes after it, with no replay and no reset, while they
//! are still in the ring and nothing replaced the stream's state meanwhile.
//! The ring is written under the terminal lock, in the same places the
//! snapshot stream position advances, so the offsets agree.
//!
//! The `generation` a viewer holds is `"<nonce>.<epoch>"`. The nonce names this
//! terminal instance (a recreated terminal has a new one, so an offset of the
//! old one never matches). The epoch counts the events that change what a
//! mirror shows besides the bytes (a resize or host replay, a color change):
//! a viewer that held another epoch gets today's replay.

use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

/// Bytes kept per terminal.
pub const RESUME_RING_BYTES: usize = 4 * 1024 * 1024;

/// Where a stream stands: terminal nonce, epoch and the offset after its last byte.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(test, derive(Default))]
pub struct StreamStamp {
    pub nonce: u64,
    pub epoch: u64,
    pub offset: u64,
}

impl StreamStamp {
    /// The opaque `generation` string of the wire.
    pub fn generation(&self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut buf = [0u8; 37];
        let mut hex_buf = [0u8; 16];
        let mut hex_start = hex_buf.len();
        let mut n = self.nonce;
        loop {
            hex_start = hex_start.saturating_sub(1);
            if let Some(slot) = hex_buf.get_mut(hex_start) {
                *slot = HEX.get(usize::from((n & 0xf) as u8)).copied().unwrap_or(b'0');
            }
            n >>= 4;
            if n == 0 {
                break;
            }
        }
        let mut dec_buf = [0u8; 20];
        let mut dec_start = dec_buf.len();
        let mut e = self.epoch;
        loop {
            dec_start = dec_start.saturating_sub(1);
            let digit = u8::try_from(e % 10).unwrap_or(0);
            if let Some(slot) = dec_buf.get_mut(dec_start) {
                *slot = b'0'.saturating_add(digit);
            }
            e /= 10;
            if e == 0 {
                break;
            }
        }
        let hex = hex_buf.get(hex_start..).unwrap_or_default();
        let dec = dec_buf.get(dec_start..).unwrap_or_default();
        let mut len = 0usize;
        if let Some(dst) = buf.get_mut(..hex.len()) {
            dst.copy_from_slice(hex);
            len = hex.len();
        }
        if let Some(dot) = buf.get_mut(len) {
            *dot = b'.';
            len = len.saturating_add(1);
        }
        let end = len.saturating_add(dec.len());
        if let Some(dst) = buf.get_mut(len..end) {
            dst.copy_from_slice(dec);
            len = end;
        }
        std::str::from_utf8(buf.get(..len).unwrap_or_default()).unwrap_or_default().to_owned()
    }

    /// The nonce and epoch of a `generation` string.
    pub fn parse_generation(text: &str) -> Option<(u64, u64)> {
        let (nonce, epoch) = text.split_once('.')?;
        Some((u64::from_str_radix(nonce, 16).ok()?, epoch.parse().ok()?))
    }
}

/// Contiguous circular byte buffer bounded strictly at `budget` bytes.
///
/// Grows lazily for small/idle terminals up to `budget` using `reserve_exact`
/// clamped to `budget`, then overwrites in place with at most two
/// `copy_from_slice` calls (`memcpy`). Unlike `VecDeque<u8>::extend` followed
/// by `drain`, peak capacity never doubles past `budget` (4 MiB vs 8 MiB per
/// active terminal).
#[derive(Default)]
struct ByteRing {
    buf: Vec<u8>,
    /// Index of the oldest byte in `buf`. Always `0` while `buf.len() < budget`.
    head: usize,
}

impl ByteRing {
    fn new() -> Self {
        Self::default()
    }

    #[inline]
    fn len(&self) -> usize {
        self.buf.len()
    }

    #[cfg(test)]
    #[inline]
    fn capacity(&self) -> usize {
        self.buf.capacity()
    }

    fn append(&mut self, output: &[u8], budget: usize) {
        if budget == 0 || output.is_empty() {
            return;
        }
        if output.len() >= budget {
            let (_, tail) = output
                .split_at_checked(output.len().saturating_sub(budget))
                .unwrap_or(([].as_slice(), output));
            if self.buf.len() == budget {
                self.buf.copy_from_slice(tail);
            } else {
                let mut next = Vec::with_capacity(budget);
                next.extend_from_slice(tail);
                self.buf = next;
            }
            self.head = 0;
            return;
        }
        if self.buf.len() < budget {
            let total = self.buf.len().saturating_add(output.len());
            if total <= budget {
                if total > self.buf.capacity() {
                    let target = self.buf.capacity().saturating_mul(2).max(total).min(budget);
                    self.buf.reserve_exact(target.saturating_sub(self.buf.len()));
                }
                self.buf.extend_from_slice(output);
                return;
            }
            let keep = budget.saturating_sub(output.len());
            let drop_prefix = self.buf.len().saturating_sub(keep);
            if self.buf.capacity() >= budget {
                self.buf.copy_within(drop_prefix.., 0);
                self.buf.truncate(keep);
                self.buf.extend_from_slice(output);
            } else {
                let mut next = Vec::with_capacity(budget);
                next.extend_from_slice(self.buf.get(drop_prefix..).unwrap_or_default());
                next.extend_from_slice(output);
                self.buf = next;
            }
            self.head = 0;
            return;
        }
        // Steady-state circular overwrite in place: at most two `memcpy` calls.
        let first = budget.saturating_sub(self.head).min(output.len());
        let (now, later) = output.split_at_checked(first).unwrap_or((output, [].as_slice()));
        let first_end = self.head.saturating_add(first);
        if let Some(slots) = self.buf.get_mut(self.head..first_end) {
            slots.copy_from_slice(now);
        }
        let rest = output.len().saturating_sub(first);
        if rest > 0 {
            if let Some(slots) = self.buf.get_mut(..rest) {
                slots.copy_from_slice(later);
            }
            self.head = rest;
        } else {
            self.head = if first_end == budget { 0 } else { first_end };
        }
    }

    fn copy_from(&self, skip: usize) -> Vec<u8> {
        let len = self.buf.len();
        if skip >= len {
            return Vec::new();
        }
        let count = len.saturating_sub(skip);
        let mut out = Vec::with_capacity(count);
        if self.head == 0 {
            out.extend_from_slice(self.buf.get(skip..len).unwrap_or_default());
        } else {
            let sum = self.head.saturating_add(skip);
            let start = if sum >= len { sum.saturating_sub(len) } else { sum };
            let first = len.saturating_sub(start).min(count);
            out.extend_from_slice(
                self.buf.get(start..start.saturating_add(first)).unwrap_or_default(),
            );
            let rest = count.saturating_sub(first);
            if rest > 0 {
                out.extend_from_slice(self.buf.get(..rest).unwrap_or_default());
            }
        }
        out
    }
}

struct RingInner {
    bytes: ByteRing,
    /// Offset after the last byte.
    end: u64,
    epoch: u64,
}

pub struct ResumeRing {
    nonce: u64,
    budget: usize,
    inner: Mutex<RingInner>,
}

fn fresh_nonce() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let nanos =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |elapsed| {
            u64::from_le_bytes({
                let b = elapsed.as_nanos().to_le_bytes();
                [b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]
            })
        });
    let mixed =
        nanos ^ (u64::from(std::process::id()) << 40) ^ NEXT.fetch_add(1, Ordering::Relaxed);
    // splitmix64 finalizer
    let mut z = mixed.wrapping_add(0x9e37_79b9_7f4a_7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^ (z >> 31)
}

impl Default for ResumeRing {
    fn default() -> Self {
        Self::with_budget(RESUME_RING_BYTES)
    }
}

impl ResumeRing {
    pub fn with_budget(budget: usize) -> Self {
        Self {
            nonce: fresh_nonce(),
            budget,
            inner: Mutex::new(RingInner { bytes: ByteRing::new(), end: 0, epoch: 0 }),
        }
    }

    pub fn append(&self, output: &[u8]) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.end = inner.end.saturating_add(u64::try_from(output.len()).unwrap_or(u64::MAX));
        inner.bytes.append(output, self.budget);
    }

    /// The terminal ended: no viewer resumes a dead stream (`attach.rs` refuses
    /// one first), so its bytes go now, not when the tab closes. A parked tab
    /// keeps its dead runtime for as long as it stays, so a ring held until
    /// then grows the daemon with every tab a day's shows relaunched and the
    /// freeing tier parked again (docs/findings 2026-11-24-parked-tui-heap-windows).
    /// The stamp (nonce, epoch, end) stays.
    pub fn release(&self) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.bytes = ByteRing::new();
    }

    /// A change a viewer holding the old epoch cannot resume across.
    pub fn bump_epoch(&self) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.epoch = inner.epoch.saturating_add(1);
    }

    pub fn stamp(&self) -> StreamStamp {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        StreamStamp { nonce: self.nonce, epoch: inner.epoch, offset: inner.end }
    }

    /// The bytes after `offset` when the viewer's `(nonce, epoch)` is current
    /// and `offset` is still in the ring; with the stamp they bring it to.
    #[cfg(test)]
    pub fn missing_after(&self, held: (u64, u64), offset: u64) -> Option<(Vec<u8>, StreamStamp)> {
        self.missing_within(held, offset, None)
    }

    /// [`Self::missing_after`], and `None` when more than `max_bytes` are
    /// missing (counted before any byte is copied).
    pub fn missing_within(
        &self,
        (nonce, epoch): (u64, u64),
        offset: u64,
        max_bytes: Option<u64>,
    ) -> Option<(Vec<u8>, StreamStamp)> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if nonce != self.nonce || epoch != inner.epoch || offset > inner.end {
            return None;
        }
        let buffered = u64::try_from(inner.bytes.len()).unwrap_or(u64::MAX);
        let start = inner.end.saturating_sub(buffered);
        if offset < start || max_bytes.is_some_and(|max| inner.end.saturating_sub(offset) > max) {
            return None;
        }
        let skip = usize::try_from(offset.saturating_sub(start)).ok()?;
        let missing = inner.bytes.copy_from(skip);
        Some((missing, StreamStamp { nonce, epoch, offset: inner.end }))
    }
}

#[cfg(test)]
#[path = "resume_ring_tests.rs"]
mod tests;
