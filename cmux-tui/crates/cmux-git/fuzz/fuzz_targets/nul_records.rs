//! `name_status`, `numstat`, `branch_headers` and `file_list` (SWAR NUL tokens) == the
//! parsers they replaced, on any bytes.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    cmux_git::parse_reference::assert_nul_records_same(data);
});
