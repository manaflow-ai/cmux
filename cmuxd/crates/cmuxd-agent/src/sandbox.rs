//! Cross-platform process-group hygiene, stderr draining, and ephemeral MCP config files.

use crate::adapter::AgentEvent;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command};
use tokio::sync::mpsc;

type StderrSink = Arc<Mutex<Option<(String, mpsc::UnboundedSender<AgentEvent>)>>>;

/// Spawned persistent agent subprocess with isolated process group and live stderr capture.
pub(crate) struct ManagedAgentChild {
    pub child: Child,
    pub stdin: ChildStdin,
    pub stdout_lines: Lines<BufReader<ChildStdout>>,
    stderr_sink: StderrSink,
    temp_files: Vec<PathBuf>,
    #[cfg(windows)]
    job: Option<crate::sandbox_windows::WindowsJobGuard>,
}

impl ManagedAgentChild {
    pub(crate) fn spawn(
        program: String,
        args: Vec<String>,
        cwd: &str,
        env: &[(String, String)],
        sandbox_enabled: bool,
        temp_files: Vec<PathBuf>,
    ) -> Result<Self, String> {
        #[cfg(unix)]
        let (exec_prog, exec_args) =
            crate::sandbox_unix::wrap_sandbox(program, args, cwd, sandbox_enabled);
        #[cfg(windows)]
        let (exec_prog, exec_args) =
            crate::sandbox_windows::wrap_sandbox(program, args, cwd, sandbox_enabled);

        let mut cmd = Command::new(&exec_prog);
        cmd.args(&exec_args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        for (k, v) in env {
            cmd.env(k, v);
        }

        #[cfg(unix)]
        crate::sandbox_unix::configure_process_group(&mut cmd);
        #[cfg(windows)]
        crate::sandbox_windows::configure_process_group(&mut cmd);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("failed to spawn agent `{exec_prog}`: {e}"))?;

        #[cfg(windows)]
        let job = child
            .id()
            .and_then(crate::sandbox_windows::WindowsJobGuard::attach);

        let stdin = child.stdin.take().ok_or("missing agent stdin")?;
        let stdout = child.stdout.take().ok_or("missing agent stdout")?;
        let stderr = child.stderr.take();
        let stderr_sink: StderrSink = Arc::new(Mutex::new(None));

        if let Some(err_stream) = stderr {
            spawn_stderr_drain(err_stream, Arc::clone(&stderr_sink));
        }

        Ok(Self {
            child,
            stdin,
            stdout_lines: BufReader::new(stdout).lines(),
            stderr_sink,
            temp_files,
            #[cfg(windows)]
            job,
        })
    }

    pub(crate) fn attach_stderr_sink(&self, turn_id: &str, tx: mpsc::UnboundedSender<AgentEvent>) {
        *self.stderr_sink.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((turn_id.to_string(), tx));
    }

    pub(crate) fn detach_stderr_sink(&self) {
        *self.stderr_sink.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    pub(crate) async fn write_json_line(&mut self, msg: &serde_json::Value) -> Result<(), String> {
        let mut bytes = serde_json::to_vec(msg).map_err(|e| e.to_string())?;
        bytes.push(b'\n');
        self.stdin
            .write_all(&bytes)
            .await
            .map_err(|e| format!("agent stdin write failed: {e}"))?;
        self.stdin
            .flush()
            .await
            .map_err(|e| format!("agent stdin flush failed: {e}"))
    }

    /// Gracefully shut down the agent process group and reap the child (zero orphans).
    pub(crate) async fn shutdown(mut self) {
        #[cfg(unix)]
        if let Some(pid) = self.child.id() {
            crate::sandbox_unix::terminate_process_group(pid).await;
        }
        #[cfg(windows)]
        if let Some(mut j) = self.job.take() {
            j.terminate();
        }
        let _ = self.child.kill().await;
        let _ = self.child.wait().await;
        self.cleanup_temp_files();
    }

    fn cleanup_temp_files(&mut self) {
        for p in self.temp_files.drain(..) {
            let _ = std::fs::remove_file(p);
        }
    }
}

impl Drop for ManagedAgentChild {
    fn drop(&mut self) {
        self.cleanup_temp_files();
    }
}

fn spawn_stderr_drain(stderr: ChildStderr, sink: StderrSink) {
    tokio::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let guard = sink.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((turn_id, tx)) = guard.as_ref() {
                let _ = tx.send(AgentEvent::StderrLine {
                    turn_id: Some(turn_id.clone()),
                    text: trimmed.to_string(),
                });
            }
        }
    });
}

/// Write a restrictive `0600` temporary JSON file (used for Claude `--mcp-config`).
pub(crate) fn write_ephemeral_json(
    prefix: &str,
    value: &serde_json::Value,
) -> Result<PathBuf, String> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let path = std::env::temp_dir().join(format!("{prefix}-{}-{nanos}.json", std::process::id()));
    let bytes = serde_json::to_vec_pretty(value).map_err(|e| e.to_string())?;
    std::fs::write(&path, bytes).map_err(|e| format!("failed to write {}: {e}", path.display()))?;
    restrict_file(&path);
    Ok(path)
}

fn restrict_file(path: &Path) {
    #[cfg(unix)]
    crate::sandbox_unix::restrict_file_0600(path);
    #[cfg(windows)]
    crate::sandbox_windows::restrict_file_0600(path);
}
