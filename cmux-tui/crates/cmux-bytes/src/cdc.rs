//! Content-defined chunking (FastCDC with normalized chunking): cut points
//! follow content, so an insert early in a file moves only the chunks around
//! it and the rest dedup against what the receiver already holds.

/// Gear table: 256 pseudo-random u64s, fixed so cut points are stable across builds and peers.
#[allow(
    clippy::indexing_slicing,
    reason = "const fill of a 256-entry table: i < 256 by the loop bound"
)]
const GEAR: [u64; 256] = {
    let mut table = [0u64; 256];
    let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut i = 0;
    while i < 256 {
        // splitmix64
        x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = x;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        table[i] = z ^ (z >> 31);
        i = i.wrapping_add(1);
    }
    table
};

/// The gear value of one byte (a u8 always indexes the 256-entry table).
#[inline(always)]
fn gear(b: u8) -> u64 {
    GEAR.get(usize::from(b)).copied().unwrap_or(0)
}

/// Scans `slice` starting at logical offset `start`, updating `hash` with the rolling Gear
/// fingerprint and returning the first offset where `hash & mask == 0`.
///
/// Reduces each 4-byte block into a tree of `h`-independent terms (`g01`, `g23`, `g012`, `g0123`)
/// so the loop-carried dependency on `h` shrinks to one shift and one add per 4 bytes while
/// preserving bit-exact cut points.
#[inline(always)]
fn scan_gear(slice: &[u8], start: usize, hash: &mut u64, mask: u64) -> Option<usize> {
    let (chunks, rem) = slice.as_chunks::<4>();
    let mut h = *hash;
    let mut i = start;
    for &[b0, b1, b2, b3] in chunks {
        let g0 = gear(b0);
        let g1 = gear(b1);
        let g2 = gear(b2);
        let g3 = gear(b3);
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
        h = (h << 1).wrapping_add(gear(b));
        i = i.wrapping_add(1);
        if (h & mask) == 0 {
            *hash = h;
            return Some(i);
        }
    }
    *hash = h;
    None
}

/// Chunk boundaries for a given average size.
#[derive(Clone, Copy, Debug)]
pub struct Chunker {
    min: usize,
    avg: usize,
    max: usize,
    mask_small: u64,
    mask_large: u64,
}

impl Chunker {
    pub fn new(avg: usize) -> Self {
        let avg = avg.clamp(1024, 16 << 20).next_power_of_two();
        let bits = avg.trailing_zeros();
        // Normalized chunking level 2: harder to cut before avg, easier after.
        let mask = |b: u32| -> u64 { (1u64 << b).wrapping_sub(1) << 64u32.saturating_sub(b) };
        Self {
            min: avg >> 2,
            avg,
            max: avg << 2,
            mask_small: mask(bits.wrapping_add(2)),
            mask_large: mask(bits.wrapping_sub(2)),
        }
    }

    /// Length of the first chunk of `data`.
    pub fn cut(&self, data: &[u8]) -> usize {
        let n = data.len();
        if n <= self.min {
            return n;
        }
        let end = n.min(self.max);
        let normal = end.min(self.avg);
        let mut hash = 0u64;
        if let Some(cut) = scan_gear(
            data.get(self.min..normal).unwrap_or_default(),
            self.min,
            &mut hash,
            self.mask_small,
        ) {
            return cut;
        }
        if let Some(cut) =
            scan_gear(data.get(normal..end).unwrap_or_default(), normal, &mut hash, self.mask_large)
        {
            return cut;
        }
        end
    }

    /// All chunks of `data`, as (offset, len). At cas/1's sizes (64 KiB average) the cut is
    /// cas/1's own ([`cmux_cas::cdc`]), so a chunk's id is the one a CAS store already holds.
    pub fn chunks(&self, data: &[u8]) -> Vec<(usize, usize)> {
        if self.avg == cmux_cas::cdc::AVG {
            return cmux_cas::cdc::chunks(data);
        }
        let est = (data.len() >> self.avg.trailing_zeros()).saturating_add(2);
        let mut out = Vec::with_capacity(est);
        let mut at = 0;
        while at < data.len() {
            let len = self.cut(data.get(at..).unwrap_or_default());
            out.push((at, len));
            at = at.wrapping_add(len);
        }
        out
    }
}

#[cfg(test)]
#[path = "cdc_tests.rs"]
mod tests;
