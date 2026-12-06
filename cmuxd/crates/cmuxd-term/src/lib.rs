//! `cmuxd-term`: Cross-platform isolated PTY and pluggable `TerminalScreen` runtime.

pub mod ghostty_backend;
pub mod manager;
pub mod pty;
#[cfg(unix)]
mod pty_unix;
#[cfg(windows)]
mod pty_windows;
pub mod screen;

pub use manager::{DEFAULT_BYTE_RING_CAP, TerminalInfo, TerminalManager, TerminalOutputChunk};
pub use pty::{PtyProcess, PtySession, PtySpawnSpec};
pub use screen::{DEFAULT_MAX_SCROLLBACK, PlainAnsiScreen, ScreenSnapshot, TerminalScreen};
