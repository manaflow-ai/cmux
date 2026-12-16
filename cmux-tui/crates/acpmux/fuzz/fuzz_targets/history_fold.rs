//! #84131's turn ring against the pre-#84131 fold and an unbounded fold of every record
//! (`acpmux::hub::history_fold::reference::check_history_input`).
#![no_main]

libfuzzer_sys::fuzz_target!(|input: &[u8]| {
    acpmux::hub::history_fold::reference::check_history_input(input);
});
