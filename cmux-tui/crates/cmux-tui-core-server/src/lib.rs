//! Control protocol server for [`cmux_tui_core`]: Unix JSON-lines and WebSocket
//! listener, client registry, resource protocol routing, and command dispatch.
//!
//! Extracted from `cmux-tui-core` in RFD 0174 Step 5c so edits in the server/protocol layer
//! compile independently without rebuilding `cmux-tui-core`, and `cmux-tui-core` compiles
//! faster with lower peak RSS.

// `cmux_tui_core_server::` paths resolve here too: server/identify_reply.rs compiles
// `cmux-tui/src/bin/cmux-tui/identify.rs` into this crate under `bundled-identify` / tests.
extern crate self as cmux_tui_core_server;

pub mod server;
pub use server::*;
