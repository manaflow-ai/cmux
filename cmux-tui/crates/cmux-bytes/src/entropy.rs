//! A cheap estimate of whether a chunk can shrink: order-0 byte entropy over
//! a few evenly spaced windows. Random, encrypted and compressed data reads
//! near 8 bits per byte; source text reads 4 to 5.5.

use std::sync::LazyLock;

/// Precomputed `c * log2(c)` for small byte frequencies, avoiding up to 256 `f64::log2` calls
/// and 256 divisions per chunk via `H = log2(T) - sum(c * log2(c)) / T`.
static C_LOG2_C: LazyLock<[f64; 513]> = LazyLock::new(|| {
    std::array::from_fn(|c| {
        if c <= 1 {
            0.0
        } else {
            let f = c as f64;
            f * f.log2()
        }
    })
});

/// Counts one byte (a u8 always indexes the 256-entry table).
#[inline(always)]
fn bump(counts: &mut [u32; 256], b: u8) {
    if let Some(c) = counts.get_mut(usize::from(b)) {
        *c = c.wrapping_add(1);
    }
}

/// Accumulates byte frequencies across four independent banks to eliminate store-to-load
/// forwarding stalls on repeated ASCII characters.
#[inline]
fn count_slice(
    c0: &mut [u32; 256],
    c1: &mut [u32; 256],
    c2: &mut [u32; 256],
    c3: &mut [u32; 256],
    slice: &[u8],
) {
    let (chunks, rem) = slice.as_chunks::<8>();
    for &[b0, b1, b2, b3, b4, b5, b6, b7] in chunks {
        bump(c0, b0);
        bump(c1, b1);
        bump(c2, b2);
        bump(c3, b3);
        bump(c0, b4);
        bump(c1, b5);
        bump(c2, b6);
        bump(c3, b7);
    }
    for &b in rem {
        bump(c0, b);
    }
}

/// Bits per byte of `bytes`, sampled from up to `sample` bytes in four windows.
pub fn bits_per_byte(bytes: &[u8], sample: usize) -> f64 {
    if bytes.is_empty() {
        return 0.0;
    }
    let mut c0 = [0u32; 256];
    let mut c1 = [0u32; 256];
    let mut c2 = [0u32; 256];
    let mut c3 = [0u32; 256];
    let mut total = 0u32;
    if bytes.len() <= sample {
        count_slice(&mut c0, &mut c1, &mut c2, &mut c3, bytes);
        total = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
    } else {
        let window = (sample >> 2).max(1);
        let step = bytes.len().saturating_sub(window) / 3;
        let window_u32 = u32::try_from(window).unwrap_or(u32::MAX);
        for i in 0usize..4 {
            let start = i.saturating_mul(step);
            let end = start.saturating_add(window);
            count_slice(
                &mut c0,
                &mut c1,
                &mut c2,
                &mut c3,
                bytes.get(start..end).unwrap_or_default(),
            );
            total = total.saturating_add(window_u32);
        }
    }
    let total = f64::from(total);
    // A small sample of random bytes cannot show 8 bits: with n samples of 256 symbols the
    // plug-in estimate tops out near log2(n). Correct with Miller-Madow so the threshold means
    // the same at any sample size.
    let table = &*C_LOG2_C;
    let mut sum_c_log2_c = 0.0;
    let mut seen = 0u32;
    for i in 0..256usize {
        let c = c0
            .get(i)
            .copied()
            .unwrap_or(0)
            .wrapping_add(c1.get(i).copied().unwrap_or(0))
            .wrapping_add(c2.get(i).copied().unwrap_or(0))
            .wrapping_add(c3.get(i).copied().unwrap_or(0));
        if c > 0 {
            seen = seen.wrapping_add(1);
            if let Some(&v) = usize::try_from(c).ok().and_then(|idx| table.get(idx)) {
                sum_c_log2_c += v;
            } else {
                let cf = f64::from(c);
                sum_c_log2_c += cf * cf.log2();
            }
        }
    }
    let h = (total.log2() - sum_c_log2_c / total).max(0.0);
    (h + (f64::from(seen) - 1.0) / (2.0 * total * std::f64::consts::LN_2)).min(8.0)
}

#[cfg(test)]
#[path = "entropy_tests.rs"]
mod tests;
