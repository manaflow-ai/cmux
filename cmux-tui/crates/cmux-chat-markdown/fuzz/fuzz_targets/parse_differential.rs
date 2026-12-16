//! `parse`, `parse_tail` and `parse_inline` == the pre-#84256 parser, on any text.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let text = String::from_utf8_lossy(data);
    cmux_chat_markdown::reference::assert_same(&text);
});
