//! Link folder sync, git seed CLI, machine capability gate, and timing spans
//! extracted from `cmux-tui` so they compile in parallel ahead of the monolith
//! with zero `ghostty-vt` / Zig dependency.
#![cfg(unix)]

pub mod host;
pub mod machine_gate;
pub mod project_id;
pub mod secrets;
pub mod seed;
pub mod seed_cli;
pub mod spans;
pub mod sync_cli;

pub use host::{HostHooks, LEFT_ON_MAC_NOTE, install_host, machine_is_older, socket_timed_out};
