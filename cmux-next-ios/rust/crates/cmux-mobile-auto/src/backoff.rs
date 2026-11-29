//! How long to wait before a read that failed is tried again.

/// The first wait after a failure.
const FIRST_MS: u64 = 1_000;
/// No wait is longer than this.
const MAX_MS: u64 = 30_000;

/// The wait after `failures` reads in a row got no answer: 1 s, 2 s, 4 s and so on, at most
/// 30 s. No failure is no wait.
pub fn retry_after_ms(failures: u32) -> u64 {
    match failures {
        0 => 0,
        n => FIRST_MS.saturating_mul(1u64 << (n - 1).min(16)).min(MAX_MS),
    }
}

#[cfg(test)]
#[path = "backoff_tests.rs"]
mod tests;
