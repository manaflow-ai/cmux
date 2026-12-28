//! Daemon host supervisors (`remote_host`, `computer_use_host`,
//! `machine_state_push`), shell integration and environment helpers
//! (`shell_integration`, `shell_state`, `shell_runs`, `daemon_env`),
//! diagnostics (`diagnostics`), runtime packs and launch credentials
//! (`language_packs`, `tool_packs`, `launch_credential`), leaf runtime
//! primitives, and pure state data models extracted from `cmux-tui-core`.
//!
//! Zero dependency on `cmux-tui-core`, `cmux-tui-apps`, `cmux-tui-git`, or
//! `ghostty-vt`/Zig, enabling parallel Rust workspace compilation and fast
//! standalone unit testing.

#[allow(unused_imports)]
use cmux_startup_timings as startup_timings;
#[allow(unused_imports)]
use cmux_tui_platform::{platform, process_resources};
#[allow(unused_imports)]
use cmux_tui_util::{backoff, debug_spans, panic_free, retry};

pub mod agent_launch;
pub mod agent_start_launch;
pub mod agy_model;
pub mod chat_mark_error;
pub mod computer_use_host;
pub mod daemon_env;
pub mod device_setup;
pub mod diagnostics;
#[cfg(all(any(test, feature = "test-support"), unix))]
pub mod fork_tests;
pub mod language_packs;
pub mod launch_credential;
pub mod lock_rank;
#[cfg(unix)]
pub mod machine_state_push;
pub mod paste_pacing;
pub mod pty_input_room;
pub mod pty_write_marks;
pub mod rds_switch;
pub mod release;
pub mod remote_host;
pub mod restore_progress;
pub mod serial_lanes;
pub mod server_protocol;
pub mod shell_integration;
pub mod shell_runs;
pub mod shell_state;
pub mod socket_path;
pub mod sqlite_open;
pub mod state_models;
#[cfg(any(unix, windows))]
pub mod terminal_loss_cause;
pub mod thread_qos;
#[cfg(unix)]
pub mod tool_packs;
pub mod tree_reply_text;
