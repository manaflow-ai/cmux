//! Platform-neutral Zig-free terminal-host wire/control helpers.

pub const LIGHT_HOST_THREAD_STACK_BYTES: usize = 256 * 1024;
pub const HOST_FORCED_DRAIN_WINDOW_MS: u64 = 100;
pub const HOST_FORCED_DRAIN_WINDOW: std::time::Duration =
    std::time::Duration::from_millis(HOST_FORCED_DRAIN_WINDOW_MS);

pub mod grant_failure;
pub mod pty_replies;
pub mod room_check;
