//! Any bytes are a feed case (host grid, viewport, chunking, a stream of VT pieces and raw
//! bytes); the row-at-a-time feed must equal the byte-at-a-time feed on it and never panic.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Err(why) = cmux_terminal_projection::feed_reference::check_bytes(data) {
        panic!("{why}");
    }
});
