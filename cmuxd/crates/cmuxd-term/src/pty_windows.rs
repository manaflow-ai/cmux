#![cfg(windows)]

use crate::pty::{ExitCallback, OutputCallback, PtySession, PtySpawnSpec};
use std::io::{self, Read, Write};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;

/// Windows terminal child process backend behind the unified `PtySession` trait.
///
/// Uses safe piped process I/O with zero external crate bloat (works across Windows 10/11,
/// Windows Server Core, and Wine) and exposes the exact same `PtySession` seam for drop-in
/// ConPTY (`CreatePseudoConsole`) acceleration.
pub struct WindowsPtyProcess {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: Option<ChildStdout>,
    cols: u16,
    rows: u16,
    exit_code: Option<i32>,
}

impl WindowsPtyProcess {
    pub fn spawn(spec: &PtySpawnSpec) -> io::Result<Self> {
        let mut cmd = Command::new(&spec.program);
        cmd.args(&spec.args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if let Some(dir) = &spec.cwd {
            cmd.current_dir(dir);
        }
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        let mut child = cmd.spawn()?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        Ok(Self {
            child,
            stdin,
            stdout,
            cols: spec.cols.max(1),
            rows: spec.rows.max(1),
            exit_code: None,
        })
    }
}

impl PtySession for WindowsPtyProcess {
    fn child_pid(&self) -> i32 {
        self.child.id() as i32
    }

    fn write_all(&mut self, data: &[u8]) -> io::Result<()> {
        let stdin = self.stdin.as_mut().ok_or_else(|| {
            io::Error::new(io::ErrorKind::BrokenPipe, "windows child stdin closed")
        })?;
        stdin.write_all(data)?;
        stdin.flush()
    }

    fn resize(&mut self, cols: u16, rows: u16) -> io::Result<()> {
        self.cols = cols.max(1);
        self.rows = rows.max(1);
        Ok(())
    }

    fn try_wait(&mut self) -> Option<i32> {
        if self.exit_code.is_some() {
            return self.exit_code;
        }
        if let Ok(Some(status)) = self.child.try_wait() {
            self.exit_code = Some(status.code().unwrap_or(-1));
        }
        self.exit_code
    }

    fn terminate_and_reap(&mut self) -> Option<i32> {
        if self.exit_code.is_some() {
            return self.exit_code;
        }
        self.stdin.take();
        let _ = self.child.kill();
        if let Ok(status) = self.child.wait() {
            self.exit_code = Some(status.code().unwrap_or(-1));
        }
        self.exit_code
    }

    fn spawn_reader(
        &mut self,
        name: String,
        shutdown: Arc<AtomicBool>,
        mut on_output: OutputCallback,
        on_exit: ExitCallback,
    ) -> io::Result<JoinHandle<()>> {
        let mut stdout = self
            .stdout
            .take()
            .ok_or_else(|| io::Error::new(io::ErrorKind::Other, "windows stdout already taken"))?;
        std::thread::Builder::new().name(name).spawn(move || {
            let mut buf = [0u8; 8192];
            while !shutdown.load(Ordering::SeqCst) {
                match stdout.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => on_output(&buf[..n]),
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
            on_exit(None);
        })
    }
}

impl Drop for WindowsPtyProcess {
    fn drop(&mut self) {
        let _ = self.terminate_and_reap();
    }
}
