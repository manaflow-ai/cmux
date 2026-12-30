//! Contiguous circular byte ring buffer for a terminal's in-memory output tail.
//!
//! Replaces `VecDeque<u8>` on the per-PTY-read hot path: appends and reads copy whole slices
//! with at most two `memcpy` calls instead of draining or iterating byte by byte.

/// Fixed-cap circular byte buffer that grows lazily up to `cap` and then overwrites in place.
#[derive(Debug, Default)]
pub(super) struct TailRing {
    buf: Vec<u8>,
    head: usize,
    len: usize,
    cap: usize,
}

impl TailRing {
    pub(super) const fn with_max_bytes(cap: usize) -> Self {
        Self { buf: Vec::new(), head: 0, len: 0, cap }
    }

    pub(super) fn from_vec(bytes: Vec<u8>, cap: usize) -> Self {
        if bytes.len() <= cap {
            let len = bytes.len();
            return Self { buf: bytes, head: 0, len, cap };
        }
        let keep = bytes.get(bytes.len().saturating_sub(cap)..).unwrap_or_default().to_vec();
        let len = keep.len();
        Self { buf: keep, head: 0, len, cap }
    }

    pub(super) const fn len(&self) -> usize {
        self.len
    }

    pub(super) const fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub(super) fn clear(&mut self) {
        self.head = 0;
        self.len = 0;
    }

    /// Appends `bytes`, discarding the oldest bytes past `self.cap`. Returns how many bytes
    /// were discarded (including any prefix of `bytes` longer than `self.cap`).
    pub(super) fn push_slice(&mut self, bytes: &[u8]) -> u64 {
        if bytes.is_empty() || self.cap == 0 {
            return bytes.len() as u64;
        }
        let keep = bytes.len().min(self.cap);
        let skipped = bytes.len().saturating_sub(keep);
        let src = bytes.get(skipped..).unwrap_or_default();

        if keep == self.cap {
            let dropped = self.len.saturating_add(skipped) as u64;
            if self.buf.len() < self.cap {
                self.buf.clear();
                self.buf.reserve_exact(self.cap);
                self.buf.extend_from_slice(src);
            } else if let Some(dst) = self.buf.get_mut(..self.cap) {
                dst.copy_from_slice(src);
            }
            self.head = 0;
            self.len = self.cap;
            return dropped;
        }

        // Fast path while still below cap and contiguous from index 0: append directly to `buf`.
        let new_len = self.len.saturating_add(keep);
        if self.head == 0 && new_len <= self.cap {
            if self.buf.len() > self.len {
                self.buf.truncate(self.len);
            }
            self.buf.extend_from_slice(src);
            self.len = new_len;
            return skipped as u64;
        }

        // Ensure backing storage is materialized to full `cap` once we wrap or hit capacity.
        if self.buf.len() < self.cap {
            self.buf.resize(self.cap, 0);
        }

        let overflow = new_len.saturating_sub(self.cap);
        let write_start = self.wrap_index(self.head.saturating_add(self.len));
        let first_len = keep.min(self.cap.saturating_sub(write_start));
        let second_len = keep.saturating_sub(first_len);

        if let (Some(dst), Some(part)) = (
            self.buf.get_mut(write_start..write_start.saturating_add(first_len)),
            src.get(..first_len),
        ) {
            dst.copy_from_slice(part);
        }
        if second_len > 0
            && let (Some(dst), Some(part)) = (self.buf.get_mut(..second_len), src.get(first_len..))
        {
            dst.copy_from_slice(part);
        }

        if overflow > 0 {
            self.head = self.wrap_index(self.head.saturating_add(overflow));
            self.len = self.cap;
        } else {
            self.len = new_len;
        }
        overflow.saturating_add(skipped) as u64
    }

    /// Returns the two contiguous slices covering the ring contents in order.
    pub(super) fn as_slices(&self) -> (&[u8], &[u8]) {
        if self.len == 0 {
            return (&[], &[]);
        }
        let first_len = self.len.min(self.buf.len().saturating_sub(self.head));
        let second_len = self.len.saturating_sub(first_len);
        let first =
            self.buf.get(self.head..self.head.saturating_add(first_len)).unwrap_or_default();
        let second = self.buf.get(..second_len).unwrap_or_default();
        (first, second)
    }

    /// Copies `take` bytes starting at `skip` into `out` with at most two slice copies.
    pub(super) fn extend_range_into(&self, out: &mut Vec<u8>, skip: usize, take: usize) {
        if take == 0 || skip >= self.len {
            return;
        }
        let count = take.min(self.len.saturating_sub(skip));
        out.reserve(count);
        let (first, second) = self.as_slices();
        if skip < first.len() {
            let from_first = count.min(first.len().saturating_sub(skip));
            if let Some(slice) = first.get(skip..skip.saturating_add(from_first)) {
                out.extend_from_slice(slice);
            }
            let rem = count.saturating_sub(from_first);
            if rem > 0
                && let Some(slice) = second.get(..rem)
            {
                out.extend_from_slice(slice);
            }
        } else {
            let skip2 = skip.saturating_sub(first.len());
            if let Some(slice) = second.get(skip2..skip2.saturating_add(count)) {
                out.extend_from_slice(slice);
            }
        }
    }

    /// Allocates an exact-size `Vec<u8>` holding `take` bytes starting at `skip`.
    pub(super) fn copy_range(&self, skip: usize, take: usize) -> Vec<u8> {
        let count = take.min(self.len.saturating_sub(skip));
        let mut out = Vec::with_capacity(count);
        self.extend_range_into(&mut out, skip, count);
        out
    }

    fn wrap_index(&self, index: usize) -> usize {
        if self.cap == 0 {
            return 0;
        }
        if index >= self.cap {
            index.checked_rem(self.cap).unwrap_or(0)
        } else {
            index
        }
    }
}


#[cfg(test)]
impl Extend<u8> for TailRing {
    fn extend<T: IntoIterator<Item = u8>>(&mut self, iter: T) {
        let bytes: Vec<u8> = iter.into_iter().collect();
        let _ = self.push_slice(&bytes);
    }
}

#[cfg(test)]
mod tests {
    use super::TailRing;

    #[test]
    fn wraps_and_copies_ranges_identically_to_vecdeque() {
        let mut ring = TailRing::with_max_bytes(16);
        let mut expected = std::collections::VecDeque::new();
        for step in 0_u8..40 {
            let chunk = vec![step; usize::from(step % 7) + 1];
            let dropped = ring.push_slice(&chunk);
            let keep = chunk.len().min(16);
            let skipped = chunk.len() - keep;
            let overflow = (expected.len() + keep).saturating_sub(16);
            expected.drain(..overflow.min(expected.len()));
            expected.extend(&chunk[chunk.len() - keep..]);
            assert_eq!(dropped, (overflow + skipped) as u64);

            let exp_vec: Vec<u8> = expected.iter().copied().collect();
            assert_eq!(ring.copy_range(0, ring.len()), exp_vec);
            let (a, b) = ring.as_slices();
            let mut joined = a.to_vec();
            joined.extend_from_slice(b);
            assert_eq!(joined, exp_vec);
            for skip in 0..=exp_vec.len() {
                for take in 0..=exp_vec.len() {
                    let end = (skip + take).min(exp_vec.len());
                    assert_eq!(ring.copy_range(skip, take), &exp_vec[skip..end]);
                }
            }
        }
    }

    #[test]
    fn chunk_larger_than_cap_keeps_newest_tail() {
        let mut ring = TailRing::with_max_bytes(8);
        assert_eq!(ring.push_slice(b"abc"), 0);
        assert_eq!(ring.push_slice(b"0123456789ab"), 7);
        assert_eq!(ring.copy_range(0, 8), b"456789ab");
    }
}
