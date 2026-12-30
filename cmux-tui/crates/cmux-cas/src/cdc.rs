//! FastCDC content-defined chunking (Xia et al., USENIX ATC 2016, with normalized chunking):
//! 16 KiB minimum, 64 KiB normal, 256 KiB maximum. A boundary depends only on the 64 bytes
//! before it, so an insert or a relinked section moves the boundaries near it and no others;
//! two builds of one tree share every chunk their bytes share.
//!
//! The gear table is fixed by a splitmix64 stream from seed 0, so every client and every
//! producer cuts the same bytes at the same places. Changing it, or the sizes below, changes
//! every id: that is a new protocol version, not a tweak.

/// The smallest chunk, except a file's last.
pub const MIN: usize = 16 << 10;
/// The size the masks aim for.
pub const AVG: usize = 64 << 10;
/// The largest chunk: a boundary is forced here.
pub const MAX: usize = 256 << 10;

const BITS: u32 = AVG.trailing_zeros();
/// Before the normal size: two more bits than AVG's, so a boundary is rarer (normalization).
const MASK_S: u64 = mask(BITS + 2);
/// After it: two fewer, so a boundary comes sooner.
const MASK_L: u64 = mask(BITS - 2);

/// `n` one bits at the top of the word, where the gear hash has mixed in the most bytes.
const fn mask(n: u32) -> u64 {
    (1u64 << n).wrapping_sub(1) << 64u32.saturating_sub(n)
}

const GEAR: [u64; 256] = gear();

#[allow(
    clippy::indexing_slicing,
    reason = "i starts at zero and the loop bounds it by the 256-element table"
)]
const fn gear() -> [u64; 256] {
    let mut table = [0u64; 256];
    let mut state = 0u64;
    let mut i = 0usize;
    while i < 256 {
        state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        table[i] = z ^ (z >> 31);
        i = i.wrapping_add(1);
    }
    table
}

/// Scans `slice` starting at logical offset `start`, updating `hash` with the rolling Gear
/// fingerprint and returning the first offset where `hash & mask == 0`.
///
/// Reduces each 4-byte block into a tree of `h`-independent terms so the loop-carried
/// dependency on `h` shrinks to one shift and one add per 4 bytes while preserving bit-exact
/// cut points.
#[inline(always)]
fn scan_gear(slice: &[u8], start: usize, hash: &mut u64, mask: u64) -> Option<usize> {
    let (chunks, rem) = slice.as_chunks::<4>();
    let mut h = *hash;
    let mut i = start;
    for &[b0, b1, b2, b3] in chunks {
        let g0 = gear_entry(b0);
        let g1 = gear_entry(b1);
        let g2 = gear_entry(b2);
        let g3 = gear_entry(b3);
        let g01 = (g0 << 1).wrapping_add(g1);
        let g23 = (g2 << 1).wrapping_add(g3);
        let g012 = (g01 << 1).wrapping_add(g2);
        let g0123 = (g01 << 2).wrapping_add(g23);

        let h1 = (h << 1).wrapping_add(g0);
        let h2 = (h << 2).wrapping_add(g01);
        let h3 = (h << 3).wrapping_add(g012);
        let h4 = (h << 4).wrapping_add(g0123);
        if ((h1 & mask) == 0) | ((h2 & mask) == 0) | ((h3 & mask) == 0) | ((h4 & mask) == 0) {
            if (h1 & mask) == 0 {
                *hash = h1;
                return Some(i.wrapping_add(1));
            }
            if (h2 & mask) == 0 {
                *hash = h2;
                return Some(i.wrapping_add(2));
            }
            if (h3 & mask) == 0 {
                *hash = h3;
                return Some(i.wrapping_add(3));
            }
            *hash = h4;
            return Some(i.wrapping_add(4));
        }
        h = h4;
        i = i.wrapping_add(4);
    }
    for &b in rem {
        h = (h << 1).wrapping_add(gear_entry(b));
        i = i.wrapping_add(1);
        if (h & mask) == 0 {
            *hash = h;
            return Some(i);
        }
    }
    *hash = h;
    None
}

/// The length of the first chunk of `data` (all of it when it is no longer than [`MIN`]).
pub fn cut(data: &[u8]) -> usize {
    let n = data.len();
    if n <= MIN {
        return n;
    }
    let end = n.min(MAX);
    let normal = end.min(AVG);
    let (Some(hard), Some(easy)) = (data.get(MIN..normal), data.get(normal..end)) else {
        return end;
    };
    let mut hash = 0u64;
    if let Some(pos) = scan_gear(hard, MIN, &mut hash, MASK_S) {
        return pos;
    }
    if let Some(pos) = scan_gear(easy, normal, &mut hash, MASK_L) {
        return pos;
    }
    end
}

#[allow(
    clippy::indexing_slicing,
    reason = "a u8 indexes every entry of the 256-element gear table"
)]
#[inline(always)]
fn gear_entry(byte: u8) -> u64 {
    GEAR[usize::from(byte)]
}

/// The chunks of `data`, in order, as `(offset, len)`.
pub fn chunks(data: &[u8]) -> Vec<(usize, usize)> {
    let mut out = Vec::with_capacity((data.len() >> BITS).saturating_add(1));
    let mut at = 0usize;
    while let Some(rest) = data.get(at..).filter(|rest| !rest.is_empty()) {
        let len = cut(rest);
        out.push((at, len));
        at = at.wrapping_add(len);
    }
    out
}

#[cfg(test)]
#[path = "cdc_tests.rs"]
mod tests;
