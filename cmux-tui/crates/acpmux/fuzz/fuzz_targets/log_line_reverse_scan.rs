//! #83976's reverse log scan and head readers against the pre-#83976 code and a split of the
//! bytes (`acpmux::store::log_line::reference::check_rev_scan_input`).
#![no_main]

libfuzzer_sys::fuzz_target!(|input: &[u8]| {
    acpmux::store::log_line::reference::check_rev_scan_input(input);
});
