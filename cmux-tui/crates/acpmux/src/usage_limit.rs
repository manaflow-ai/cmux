//! Re-export shim for `acpmux_session::usage_limit` plus `recovery::annotate` integration tests.

pub use acpmux_session::usage_limit::*;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "usage_limit_tests.rs"]
mod tests;
