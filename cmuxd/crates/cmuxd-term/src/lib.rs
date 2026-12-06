//! `cmuxd-term`: Cross-platform isolated PTY (POSIX openpty + Win32 ConPTY) and
//! pluggable `TerminalScreen` (real `ghostty-vt` on macOS/Linux) runtime for `cmuxd` v2.

#[cfg(feature = "ghostty")]
pub mod ghostty_backend;
pub mod manager;
pub mod osc;
pub mod pty;
#[cfg(unix)]
pub mod pty_unix;
#[cfg(windows)]
pub mod pty_windows;
pub mod screen;

#[cfg(feature = "ghostty")]
pub use ghostty_backend::GhosttyScreen;
pub use manager::{
    DEFAULT_BYTE_RING_CAP, TerminalInfo, TerminalManager, TerminalMetaEvent, TerminalOutputChunk,
};
pub use osc::{
    ClipboardEvent, OscDelta, OscState, OscTracker, PromptMarker, TerminalNotification,
    parse_osc7_cwd,
};
pub use pty::{PtyProcess, PtySession, PtySpawnSpec};
pub use screen::{
    DEFAULT_GHOSTTY_SCROLLBACK_BYTES, DEFAULT_MAX_SCROLLBACK, DirtyRowSnapshot, PlainAnsiScreen,
    ScreenDelta, ScreenSnapshot, StyledSpan, TerminalModes, TerminalScreen,
};
