//! Content-defined chunk boundaries: a gear rolling hash with FastCDC's normalized masks (Xia et al.,
//! USENIX ATC 2016). A boundary depends only on the bytes just before it, so inserting or removing bytes
//! moves only the chunks around the edit; every other chunk keeps its id.
//!
//! Sizes: at least [`MIN`], about [`AVG`], at most [`MAX`]. A whole input under [`MIN`] is one chunk.

/// The smallest chunk (except the last).
pub const MIN: usize = 16 * 1024;
/// The size boundaries aim for.
pub const AVG: usize = 64 * 1024;
/// The largest chunk.
pub const MAX: usize = 256 * 1024;

/// Before `AVG`: two bits harder than the average (fewer early cuts).
const MASK_SMALL: u64 = mask(18);
/// After `AVG`: two bits easier (cuts come sooner past the average).
const MASK_LARGE: u64 = mask(14);

/// A mask of `bits` one bits spread over the top of a u64 (FastCDC spreads them; the gear hash's high
/// bits mix best).
const fn mask(bits: u32) -> u64 {
    let mut m = 0u64;
    let mut i = 0u32;
    while i < bits {
        // Every third bit from the top, so the ones are spread across the word.
        let shift = 63u32.wrapping_sub(i.wrapping_mul(3) & 63);
        m |= 1u64 << shift;
        i = i.wrapping_add(1);
    }
    m
}

/// 256 fixed pseudo-random words (splitmix64 from a fixed seed): part of the wire contract, because both
/// ends must cut the same boundaries for ids to match. Never change them; a new table is a new version.
const GEAR: [u64; 256] = gear();

#[allow(clippy::indexing_slicing, reason = "const fn (no get_mut); i < 256 by the loop bound")]
const fn gear() -> [u64; 256] {
    let mut table = [0u64; 256];
    let mut state: u64 = 0x636d_7578_2d62_6e64; // "cmux-bnd"
    let mut i = 0usize;
    while i < 256 {
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        table[i] = z ^ (z >> 31);
        i = i.wrapping_add(1);
    }
    table
}

#[inline]
fn gear_byte(b: u8) -> u64 {
    // A u8 always indexes the 256-word table; `get` keeps the hot loop free of panics.
    GEAR.get(usize::from(b)).copied().unwrap_or(0)
}

#[inline]
fn scan_phase(slice: &[u8], base: usize, hash: &mut u64, mask: u64) -> Option<usize> {
    let mut h = *hash;
    let mut pos = base;
    // Left shift distributes exactly over wrapping addition mod 2^64, so advancing in 3-byte
    // blocks (`h1..=h3`, `h4..=h6` using shift scales 1/2/3 that map to single-cycle `lea`)
    // cuts the loop-carried critical path and combines 3 boundary checks per branch.
    let (sixes, remainder) = slice.as_chunks::<6>();
    for &[b0, b1, b2, b3, b4, b5] in sixes {
        let g0 = gear_byte(b0);
        let g1 = gear_byte(b1);
        let g2 = gear_byte(b2);
        let g3 = gear_byte(b3);
        let g4 = gear_byte(b4);
        let g5 = gear_byte(b5);
        let k01 = (g0 << 1).wrapping_add(g1);
        let k012 = (k01 << 1).wrapping_add(g2);
        let k34 = (g3 << 1).wrapping_add(g4);
        let k345 = (k34 << 1).wrapping_add(g5);
        let h1 = (h << 1).wrapping_add(g0);
        let h2 = (h << 2).wrapping_add(k01);
        let h3 = (h << 3).wrapping_add(k012);
        if (h1 & mask == 0) | (h2 & mask == 0) | (h3 & mask == 0) {
            if h1 & mask == 0 {
                *hash = h1;
                return Some(pos.wrapping_add(1));
            }
            if h2 & mask == 0 {
                *hash = h2;
                return Some(pos.wrapping_add(2));
            }
            *hash = h3;
            return Some(pos.wrapping_add(3));
        }
        let h4 = (h3 << 1).wrapping_add(g3);
        let h5 = (h3 << 2).wrapping_add(k34);
        let h6 = (h3 << 3).wrapping_add(k345);
        if (h4 & mask == 0) | (h5 & mask == 0) | (h6 & mask == 0) {
            if h4 & mask == 0 {
                *hash = h4;
                return Some(pos.wrapping_add(4));
            }
            if h5 & mask == 0 {
                *hash = h5;
                return Some(pos.wrapping_add(5));
            }
            *hash = h6;
            return Some(pos.wrapping_add(6));
        }
        h = h6;
        pos = pos.wrapping_add(6);
    }
    for &b in remainder {
        h = (h << 1).wrapping_add(gear_byte(b));
        pos = pos.wrapping_add(1);
        if h & mask == 0 {
            *hash = h;
            return Some(pos);
        }
    }
    *hash = h;
    None
}

/// The length of the first chunk of `data` (all of it when it is short).
pub fn cut(data: &[u8]) -> usize {
    let n = data.len();
    if n <= MIN {
        return n;
    }
    let end = n.min(MAX);
    let normal = end.min(AVG);
    let mut hash = 0u64;
    if let Some(phase1) = data.get(MIN..normal)
        && let Some(cut_at) = scan_phase(phase1, MIN, &mut hash, MASK_SMALL)
    {
        return cut_at;
    }
    if let Some(phase2) = data.get(normal..end)
        && let Some(cut_at) = scan_phase(phase2, normal, &mut hash, MASK_LARGE)
    {
        return cut_at;
    }
    end
}

/// Every chunk of `data`, in order, as slices that tile it.
pub fn chunks(data: &[u8]) -> impl Iterator<Item = &[u8]> {
    let mut rest = data;
    std::iter::from_fn(move || {
        if rest.is_empty() {
            return None;
        }
        let (head, tail) = rest.split_at(cut(rest));
        rest = tail;
        Some(head)
    })
}

#[cfg(test)]
#[path = "cdc_tests.rs"]
mod tests;
