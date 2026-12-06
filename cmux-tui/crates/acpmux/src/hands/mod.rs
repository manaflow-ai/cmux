//! Remote hands: a chat's file and shell tool calls run on another of the person's machines
//! while its model loop stays here (design: "acpmux remote hands", 2026-12-06).
//!
//! - [`link`]: the asking side. `call(machine, action, params, bound)` sends one `hands.*` call
//!   over the hub carrier's machine-call service, from inside the daemon with no process and
//!   no socket hop, or from a CLI (`acpmux run-on`) through this machine's daemon socket.
//! - [`mcp`]: the chat's side. The `cmux-hands` MCP server (bash, read, write, edit, glob,
//!   grep) a chat with a hands machine gets in place of its own file and shell tools.
//! - [`target`]: the answering side. A `hands.*` call becomes the hand's own file or command
//!   action and runs under this machine's grant and policy (`machine_files.rs`), the same gate
//!   every other machine call meets.

pub mod link;
pub mod mcp;
pub mod target;
