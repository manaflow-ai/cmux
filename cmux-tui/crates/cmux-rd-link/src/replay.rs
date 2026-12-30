//! A sliding replay window over sealed-packet nonces (as in RFC 6479): a
//! nonce is accepted once, and only if it is newer than the window's floor.

/// Nonces behind the newest one that are still accepted (once each).
const WINDOW: u64 = 2048;
const WINDOW_MASK: u64 = WINDOW - 1;
const WORDS: usize = 32;
const WORD_MASK: u64 = (WORDS as u64) - 1;

#[derive(Debug)]
pub struct ReplayWindow {
    /// The newest accepted nonce plus one (0: nothing accepted yet).
    top: u64,
    bits: [u64; WORDS],
}

impl Default for ReplayWindow {
    fn default() -> Self {
        Self { top: 0, bits: [0; WORDS] }
    }
}

impl ReplayWindow {
    #[inline]
    fn slot(nonce: u64) -> (usize, u64) {
        let word = usize::try_from((nonce >> 6) & WORD_MASK).unwrap_or(0);
        (word, 1u64 << (nonce & 63))
    }

    /// Whether `nonce` may be opened (not seen, not too old). Call
    /// [`ReplayWindow::accept`] only after it authenticated.
    #[inline]
    pub fn check(&self, nonce: u64) -> bool {
        if nonce >= self.top {
            return true;
        }
        if self.top.wrapping_sub(nonce) > WINDOW {
            return false;
        }
        let (word, bit) = Self::slot(nonce);
        self.bits.get(word).is_some_and(|w| w & bit == 0)
    }

    #[inline]
    pub fn accept(&mut self, nonce: u64) {
        if nonce == self.top {
            // In-order fast path: clearing then setting the same bit is just setting it.
            self.top = nonce.wrapping_add(1);
            let (word, bit) = Self::slot(nonce);
            if let Some(w) = self.bits.get_mut(word) {
                *w |= bit;
            }
            return;
        }
        if nonce > self.top {
            let advance = nonce.wrapping_sub(self.top).saturating_add(1);
            if advance >= WINDOW {
                self.bits = [0; WORDS];
            } else {
                // Clear `[self.top, nonce]` in O(advance / 64) word operations.
                let mut cur = self.top;
                let mut rem = advance;
                while rem > 0 {
                    let word = usize::try_from((cur >> 6) & WORD_MASK).unwrap_or(0);
                    let bit_off = cur & 63;
                    let avail = 64u64.wrapping_sub(bit_off);
                    if bit_off == 0 && rem >= 64 {
                        if let Some(w) = self.bits.get_mut(word) {
                            *w = 0;
                        }
                        cur = cur.wrapping_add(64);
                        rem = rem.wrapping_sub(64);
                    } else {
                        let count = rem.min(avail);
                        let mask = if count == 64 {
                            u64::MAX
                        } else {
                            ((1u64 << count).wrapping_sub(1)) << bit_off
                        };
                        if let Some(w) = self.bits.get_mut(word) {
                            *w &= !mask;
                        }
                        cur = cur.wrapping_add(count);
                        rem = rem.wrapping_sub(count);
                    }
                }
            }
            self.top = nonce.wrapping_add(1);
        }
        let (word, bit) = Self::slot(nonce);
        if let Some(w) = self.bits.get_mut(word) {
            *w |= bit;
        }
    }
}

#[allow(dead_code)]
const _: () = assert!(WINDOW == (WORDS as u64) * 64 && (WINDOW & WINDOW_MASK) == 0);
