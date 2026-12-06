//! `exec {argv, cwd, timeout_ms}`: sandbox profile only (policy.rs refuses it
//! on a mac hand). The request names the argv and folder; it never sets the
//! environment, PATH or which binary a name means: the program runs with the
//! hand's own environment.
//!
//! With `spill` (a remote hands call's bash, `hands/target.rs`) a stream past
//! [`SPILL_INLINE`] bytes is written whole to a file under the given folder and
//! the answer carries its head and tail and the file's path, so a big output's
//! bytes stay on this machine.

use super::HandError;
use serde_json::{Value, json};
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;

const DEFAULT_TIMEOUT_MS: u64 = 120_000;
const MAX_TIMEOUT_MS: u64 = 600_000;
const MAX_OUTPUT: usize = 256 * 1024;
/// With spill: the bytes of a stream the answer carries, half from its head and
/// half from its tail (Claude Code's own Bash tool keeps 30000 characters).
pub const SPILL_INLINE: usize = 30_000;
/// With spill: the most a stream's file holds; past it the file is cut.
const SPILL_MAX: u64 = 1 << 30;
/// How long output may still arrive after the program ended.
const DRAIN_GRACE: Duration = Duration::from_secs(5);

async fn drain<R: tokio::io::AsyncRead + Unpin>(mut r: R) -> (String, bool) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    let mut cut = false;
    loop {
        match r.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let room = MAX_OUTPUT.saturating_sub(buf.len());
                buf.extend_from_slice(&chunk[..n.min(room)]);
                cut |= n > room;
            }
        }
    }
    (String::from_utf8_lossy(&buf).into_owned(), cut)
}

/// One stream read with spill: its inline text (all of it, or head + a marker +
/// tail), its byte count, and the file holding all of it once it outgrew the
/// inline size.
#[derive(Default)]
pub(crate) struct Spilled {
    pub text: String,
    pub bytes: u64,
    pub path: Option<std::path::PathBuf>,
    pub cut: bool,
}

pub(crate) async fn drain_spilling<R: tokio::io::AsyncRead + Unpin>(
    mut r: R,
    file: std::path::PathBuf,
) -> Spilled {
    use tokio::io::AsyncWriteExt;
    let half = SPILL_INLINE / 2;
    let mut head: Vec<u8> = Vec::new();
    let mut tail: std::collections::VecDeque<u8> = std::collections::VecDeque::new();
    let mut out: Option<tokio::fs::File> = None;
    let mut bytes = 0u64;
    let mut cut = false;
    let mut chunk = [0u8; 16384];
    loop {
        let n = match r.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        let data = &chunk[..n];
        let was = bytes;
        bytes += n as u64;
        if out.is_none() && bytes as usize > SPILL_INLINE {
            // Outgrew the inline size: everything so far goes to the file first.
            let mut opts = tokio::fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            opts.mode(0o600);
            if let Ok(mut f) = opts.open(&file).await {
                let mut ok = f.write_all(&head).await.is_ok();
                let (a, b) = tail.as_slices();
                ok = ok && f.write_all(a).await.is_ok() && f.write_all(b).await.is_ok();
                if ok {
                    out = Some(f);
                }
            }
            if out.is_none() {
                cut = true;
            }
        }
        if let Some(f) = out.as_mut() {
            if was < SPILL_MAX {
                let room = (SPILL_MAX - was).min(n as u64) as usize;
                if f.write_all(&data[..room]).await.is_err() {
                    cut = true;
                }
                cut |= room < n;
            }
        }
        // Head first, then a tail of at most `half` bytes.
        let take = half.saturating_sub(head.len()).min(n);
        head.extend_from_slice(&data[..take]);
        tail.extend(&data[take..]);
        while tail.len() > half {
            tail.pop_front();
        }
    }
    if let Some(mut f) = out.take() {
        let _ = f.flush().await;
    }
    let spilled = bytes as usize > SPILL_INLINE;
    let mut text = String::from_utf8_lossy(&head).into_owned();
    if spilled {
        let shown = head.len() + tail.len();
        let at = if cut { "not kept whole" } else { "kept whole on this machine" };
        text.push_str(&format!(
            "\n[... {} of {bytes} bytes not shown; {at}: {} ...]\n",
            bytes as usize - shown,
            file.display()
        ));
    }
    let (a, b) = tail.as_slices();
    let mut rest = a.to_vec();
    rest.extend_from_slice(b);
    text.push_str(&String::from_utf8_lossy(&rest));
    Spilled { text, bytes, path: (spilled && !cut).then_some(file), cut }
}

/// Kills the run's whole process group when dropped: at the end of a run, and
/// when the request is cancelled (its caller went away) mid-run.
struct GroupKill(Option<u32>);

impl Drop for GroupKill {
    fn drop(&mut self) {
        // A background child (`sh -c 'x &'`) would hold the pipes open and
        // outlive the request.
        #[cfg(unix)]
        if let Some(pid) = self.0 {
            unsafe { libc::kill(-(pid as i32), libc::SIGKILL) };
        }
    }
}

pub async fn run(argv: &[String], cwd: &Path, timeout_ms: Option<u64>) -> Result<Value, HandError> {
    run_spilling(argv, cwd, timeout_ms, None).await
}

/// [`run`], and with `spill` set each stream past [`SPILL_INLINE`] bytes is kept
/// whole in a file in that folder (made 0700 if missing).
pub async fn run_spilling(
    argv: &[String],
    cwd: &Path,
    timeout_ms: Option<u64>,
    spill: Option<&Path>,
) -> Result<Value, HandError> {
    let (program, args) =
        argv.split_first().ok_or_else(|| HandError::new("exec.bad_argv", "argv is empty"))?;
    let timeout =
        Duration::from_millis(timeout_ms.unwrap_or(DEFAULT_TIMEOUT_MS).min(MAX_TIMEOUT_MS));
    if let Some(dir) = spill {
        let mut b = std::fs::DirBuilder::new();
        b.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            b.mode(0o700);
        }
        b.create(dir).map_err(|e| {
            HandError::new("exec.spill", format!("cannot make {}: {e}", dir.display()))
        })?;
    }
    let mut cmd = tokio::process::Command::new(program);
    cmd.args(args)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    cmd.process_group(0);
    let started = std::time::Instant::now();
    let mut child =
        cmd.spawn().map_err(|e| HandError::new("exec.spawn", format!("{program}: {e}")))?;
    let group = GroupKill(child.id());
    let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
        let _ = child.kill().await;
        return Err(HandError::new("exec.spawn", format!("{program}: no output pipes")));
    };
    let Some(dir) = spill else {
        let out = tokio::spawn(drain(stdout));
        let err = tokio::spawn(drain(stderr));
        let (status, timed_out) = wait(&mut child, timeout).await;
        drop(group);
        let collect = |h: tokio::task::JoinHandle<(String, bool)>| async move {
            tokio::time::timeout(DRAIN_GRACE, h).await.ok().and_then(Result::ok).unwrap_or_default()
        };
        let (stdout, out_cut) = collect(out).await;
        let (stderr, err_cut) = collect(err).await;
        return Ok(json!({
            "exit": status.and_then(|s| s.code()),
            "timed_out": timed_out,
            "stdout": stdout,
            "stderr": stderr,
            "truncated": out_cut || err_cut,
            "ms": started.elapsed().as_millis() as u64,
        }));
    };
    let stem = format!(
        "{}-{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or_default(),
        child.id().unwrap_or_default()
    );
    // Aborted with the request: a drain task holds only its pipe and its file.
    let out = AbortOnDrop(tokio::spawn(drain_spilling(stdout, dir.join(format!("{stem}.out")))));
    let err = AbortOnDrop(tokio::spawn(drain_spilling(stderr, dir.join(format!("{stem}.err")))));
    let (status, timed_out) = wait(&mut child, timeout).await;
    drop(group);
    let collect = |mut h: AbortOnDrop<Spilled>| async move {
        tokio::time::timeout(DRAIN_GRACE, &mut h.0)
            .await
            .ok()
            .and_then(Result::ok)
            .unwrap_or_default()
    };
    let o = collect(out).await;
    let e = collect(err).await;
    let path = |p: &Option<std::path::PathBuf>| p.as_ref().map(|p| p.display().to_string());
    Ok(json!({
        "exit": status.and_then(|s| s.code()),
        "timed_out": timed_out,
        "stdout": o.text,
        "stderr": e.text,
        "truncated": o.cut || e.cut,
        "stdout_bytes": o.bytes,
        "stderr_bytes": e.bytes,
        "stdout_path": path(&o.path),
        "stderr_path": path(&e.path),
        "ms": started.elapsed().as_millis() as u64,
    }))
}

struct AbortOnDrop<T>(tokio::task::JoinHandle<T>);

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn wait(
    child: &mut tokio::process::Child,
    timeout: Duration,
) -> (Option<std::process::ExitStatus>, bool) {
    match tokio::time::timeout(timeout, child.wait()).await {
        Ok(s) => (s.ok(), false),
        Err(_) => {
            let _ = child.kill().await;
            (None, true)
        }
    }
}
