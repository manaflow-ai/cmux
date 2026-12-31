//! Re-export shim for `acpmux_session::cited_memory` plus `harness_magic` key-parity check.

pub use acpmux_session::cited_memory::*;

#[cfg(all(test, acpmux_tests_rest))]
mod harness_magic_tests {
    use super::*;

    #[test]
    fn cited_memory_keys_match_harness_magic() {
        assert_eq!(crate::hub::harness_magic::setting_key(FEATURE), SETTING_ENABLED);
        assert_eq!(crate::hub::harness_magic::env_key(FEATURE), KILL_ENV);
    }
}
