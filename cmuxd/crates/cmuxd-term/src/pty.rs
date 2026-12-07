use std::io;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::thread::JoinHandle;

#[cfg(unix)]
pub use crate::pty_unix::UnixPtyProcess as PtyProcess;

#[cfg(windows)]
pub use crate::pty_windows::WindowsPtyProcess as PtyProcess;

/// Default cell pixel width/height reported to PTY `winsize` and `ghostty-vt` resize.
pub const DEFAULT_CELL_WIDTH_PX: u16 = 8;
pub const DEFAULT_CELL_HEIGHT_PX: u16 = 16;

/// Truthful default `TERM` for child shells (matching `cmux-tui-core::surface::options`).
pub fn default_child_term() -> String {
    if let Ok(explicit) = std::env::var("CMUX_TUI_TERM").or_else(|_| std::env::var("CMUX_MUX_TERM"))
        && !explicit.is_empty()
    {
        return explicit;
    }
    if std::env::var("TERM").ok().as_deref() == Some("xterm-ghostty") {
        "xterm-ghostty".to_string()
    } else {
        "xterm-256color".to_string()
    }
}

/// Cross-platform options for spawning a terminal child process.
#[derive(Debug, Clone)]
pub struct PtySpawnSpec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    pub cols: u16,
    pub rows: u16,
    pub cell_width_px: u16,
    pub cell_height_px: u16,
}

impl Default for PtySpawnSpec {
    fn default() -> Self {
        #[cfg(unix)]
        let program = std::env::var("SHELL").unwrap_or_else(|_| "/bin/sh".to_string());
        #[cfg(windows)]
        let program = std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".to_string());
        Self {
            program,
            args: Vec::new(),
            cwd: None,
            env: vec![
                ("TERM".to_string(), default_child_term()),
                ("COLORTERM".to_string(), "truecolor".to_string()),
            ],
            cols: 80,
            rows: 24,
            cell_width_px: DEFAULT_CELL_WIDTH_PX,
            cell_height_px: DEFAULT_CELL_HEIGHT_PX,
        }
    }
}

/// Live foreground process metadata inspected directly from the OS PTY.
#[derive(Debug, Clone, Default)]
pub struct ForegroundProcessInfo {
    pub pid: i32,
    pub foreground_pid: Option<i32>,
    pub foreground_executable: Option<String>,
    pub foreground_cwd: Option<String>,
}

/// Callback invoked whenever a platform PTY backend produces output bytes.
pub type OutputCallback = Box<dyn FnMut(&[u8]) + Send + 'static>;

/// Callback invoked once the platform PTY reader observes child termination.
pub type ExitCallback = Box<dyn FnOnce(Option<i32>) + Send + 'static>;

/// OS-agnostic terminal child process backend implemented for Unix POSIX PTYs and Windows.
pub trait PtySession: Send {
    fn child_pid(&self) -> i32;
    fn foreground_process(&self) -> ForegroundProcessInfo {
        ForegroundProcessInfo {
            pid: self.child_pid(),
            foreground_pid: Some(self.child_pid()),
            foreground_executable: None,
            foreground_cwd: None,
        }
    }
    fn write_all(&mut self, data: &[u8]) -> io::Result<()>;
    fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width_px: u16,
        cell_height_px: u16,
    ) -> io::Result<()>;
    /// Drain any already-readable non-blocking PTY bytes on the old grid before a resize ioctl.
    fn try_drain_nonblocking(&mut self, _buf: &mut [u8]) -> usize {
        0
    }
    fn try_wait(&mut self) -> Option<i32>;
    fn terminate_and_reap(&mut self) -> Option<i32>;
    fn spawn_reader(
        &mut self,
        name: String,
        shutdown: Arc<AtomicBool>,
        on_output: OutputCallback,
        on_exit: ExitCallback,
    ) -> io::Result<JoinHandle<()>>;
}
