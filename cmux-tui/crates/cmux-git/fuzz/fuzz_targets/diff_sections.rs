//! `patches`, `blob_fingerprints`, `patches_and_fingerprints` and `truncate_patch` (the
//! single-pass SWAR section scan) == the parsers they replaced, on any bytes.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    cmux_git::parse_reference::assert_diff_sections_same(data);
});
