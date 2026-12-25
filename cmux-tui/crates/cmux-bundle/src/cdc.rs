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
    let mut i = 0;
    while i < bits {
        // Every third bit from the top, so the ones are spread across the word.
        m |= 1u64 << (63 - (i * 3) % 64);
        i += 1;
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
    let mut i = 0;
    while i < 256 {
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        table[i] = z ^ (z >> 31);
        i += 1;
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
    let mut chunks = slice.chunks_exact(4);
    let mut pos = base;
    for chunk in chunks.by_ref() {
        let &[b0, b1, b2, b3] = chunk else {
            break;
        };
        h = (h << 1).wrapping_add(gear_byte(b0));
        if h & mask == 0 {
            *hash = h;
            return Some(pos + 1);
        }
        h = (h << 1).wrapping_add(gear_byte(b1));
        if h & mask == 0 {
            *hash = h;
            return Some(pos + 2);
        }
        h = (h << 1).wrapping_add(gear_byte(b2));
        if h & mask == 0 {
            *hash = h;
            return Some(pos + 3);
        }
        h = (h << 1).wrapping_add(gear_byte(b3));
        if h & mask == 0 {
            *hash = h;
            return Some(pos + 4);
        }
        pos += 4;
    }
    for &b in chunks.remainder() {
        h = (h << 1).wrapping_add(gear_byte(b));
        pos += 1;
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
