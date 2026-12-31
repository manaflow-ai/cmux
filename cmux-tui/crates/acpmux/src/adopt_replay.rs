//! Re-export shim for `acpmux_session::adopt_replay` plus `transcript_page_tests`.

pub use acpmux_session::adopt_replay::*;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "transcript_page_tests.rs"]
mod transcript_page_tests;
