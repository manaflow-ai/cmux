//! Unix process-scope and PTY-lock host helpers.

pub mod host_scope;
#[cfg(target_os = "linux")]
pub mod host_scope_watch;
pub mod pty_lock;
