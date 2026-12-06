use std::io;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::thread::JoinHandle;

#[cfg(unix)]
pub use crate::pty_unix::UnixPtyProcess as PtyProcess;

#[cfg(windows)]
pub use crate::pty_windows::WindowsPtyProcess as PtyProcess;

/// Cross-platform options for spawning a terminal child process.
#[derive(Debug, Clone)]
pub struct PtySpawnSpec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    pub cols: u16,
    pub rows: u16,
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
            env: vec![("TERM".to_string(), "xterm-256color".to_string())],
            cols: 80,
            rows: 24,
        }
    }
}

/// Callback invoked whenever a platform PTY backend produces output bytes.
pub type OutputCallback = Box<dyn FnMut(&[u8]) + Send + 'static>;

/// Callback invoked once the platform PTY reader observes child termination.
pub type ExitCallback = Box<dyn FnOnce(Option<i32>) + Send + 'static>;

/// OS-agnostic terminal child process backend implemented for Unix POSIX PTYs and Windows.
pub trait PtySession: Send {
    fn child_pid(&self) -> i32;
    fn write_all(&mut self, data: &[u8]) -> io::Result<()>;
    fn resize(&mut self, cols: u16, rows: u16) -> io::Result<()>;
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
