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
#[inline]
fn bump(counts: &mut [u32; 256], b: u8) {
    if let Some(c) = counts.get_mut(usize::from(b)) {
        *c += 1;
    }
}

/// Bits per byte of `bytes`, sampled from up to `sample` bytes in four windows.
pub fn bits_per_byte(bytes: &[u8], sample: usize) -> f64 {
    if bytes.is_empty() {
        return 0.0;
    }
    let mut counts = [0u32; 256];
    let mut total = 0u32;
    if bytes.len() <= sample {
        for &b in bytes {
            bump(&mut counts, b);
        }
        total = bytes.len() as u32;
    } else {
        let window = (sample / 4).max(1);
        let step = (bytes.len() - window) / 3;
        for i in 0..4 {
            for &b in bytes.get(i * step..i * step + window).unwrap_or_default() {
                bump(&mut counts, b);
            }
            total += window as u32;
        }
    }
    let total = f64::from(total);
    // A small sample of random bytes cannot show 8 bits: with n samples of 256 symbols the
    // plug-in estimate tops out near log2(n). Correct with Miller-Madow so the threshold means
    // the same at any sample size.
    let table = &*C_LOG2_C;
    let mut sum_c_log2_c = 0.0;
    let mut seen = 0u32;
    for c in counts {
        if c > 0 {
            seen += 1;
            if let Some(&v) = table.get(c as usize) {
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
