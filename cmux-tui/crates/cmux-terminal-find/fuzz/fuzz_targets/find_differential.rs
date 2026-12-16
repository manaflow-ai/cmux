//! Any bytes are a find case (query, toggles, a screen of rows with wide cells and soft wraps,
//! paging); the fast find must equal the reference on it and never panic.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Err(why) = cmux_terminal_find::reference::check_bytes(data) {
        panic!("{why}");
    }
});
