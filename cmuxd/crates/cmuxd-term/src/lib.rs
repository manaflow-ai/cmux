//! `cmuxd-term`: Isolated POSIX PTY and pluggable `TerminalScreen` runtime.

pub mod ghostty_backend;
pub mod manager;
pub mod pty;
pub mod screen;

pub use manager::{DEFAULT_BYTE_RING_CAP, TerminalInfo, TerminalManager, TerminalOutputChunk};
pub use pty::{PtyProcess, PtySpawnSpec};
pub use screen::{DEFAULT_MAX_SCROLLBACK, PlainAnsiScreen, ScreenSnapshot, TerminalScreen};
