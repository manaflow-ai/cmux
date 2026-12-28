//! The kept `lane-gh serve` children behind `pr_poller`'s broker reads (`broker_get`).

use serde_json::{Value, json};

use super::{BROKER, GH_TIMEOUT};

/// A kept `lane-gh serve` child: requests go to its stdin a line each, replies come back a line each.
struct ServeChild {
    _child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    stdout: tokio::io::BufReader<tokio::process::ChildStdout>,
    /// Whether it ever answered: a child that dies before its first reply has no `serve` mode.
    replied: bool,
}

/// Children kept between requests. The pool is sized by demand, with no number chosen: a request
/// takes an idle child or starts one, so it grows to the reads in flight at once; a child comes
/// back only while fewer idle ones wait than reads are in flight (and always one), so it shrinks
/// to a single child as the reads thin out.
static IDLE: std::sync::Mutex<Vec<ServeChild>> = std::sync::Mutex::new(Vec::new());
static IN_FLIGHT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
/// Set when this `lane-gh` has no `serve`: every read after goes the process-per-call way.
static SERVE_OFF: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static SERVE_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

fn start_serve(program: &std::path::Path) -> std::io::Result<ServeChild> {
    let mut child = tokio::process::Command::new(program)
        .arg("serve")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let missing = || std::io::Error::other("no pipe");
    let stdin = child.stdin.take().ok_or_else(missing)?;
    let stdout = tokio::io::BufReader::new(child.stdout.take().ok_or_else(missing)?);
    Ok(ServeChild { _child: child, stdin, stdout, replied: false })
}

/// One request and its reply over a kept child; an `Err` is the child's: gone, or silent past
/// [`GH_TIMEOUT`].
async fn serve_round(c: &mut ServeChild, repo: &str, args: &Value) -> Result<Value, String> {
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _};
    let id = SERVE_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let line = format!("{}\n", json!({"id": id, "tool": "get", "repo": repo, "args": args}));
    let round = async {
        c.stdin.write_all(line.as_bytes()).await.map_err(|e| e.to_string())?;
        c.stdin.flush().await.map_err(|e| e.to_string())?;
        let mut reply = String::new();
        loop {
            reply.clear();
            if c.stdout.read_line(&mut reply).await.map_err(|e| e.to_string())? == 0 {
                return Err("closed".to_owned());
            }
            // Only the child's own reply lines: anything else on its stdout is not ours.
            if let Ok(v) = serde_json::from_str::<Value>(&reply)
                && v.get("id").and_then(Value::as_u64) == Some(id)
            {
                return Ok(v);
            }
        }
    };
    match tokio::time::timeout(GH_TIMEOUT, round).await {
        Ok(Ok(v)) => {
            c.replied = true;
            Ok(v)
        }
        Ok(Err(e)) => Err(e),
        Err(_) => Err(format!("{BROKER} did not answer in {}s", GH_TIMEOUT.as_secs())),
    }
}

/// `lane-gh get` of `repo` and `args` over a `serve` child. `None`: no such mode here (an old
/// `lane-gh`, or a child that died before answering), so the caller spawns per call. A child that
/// died after answering is replaced once for this request.
pub(super) async fn serve_call(
    program: &std::path::Path,
    repo: &str,
    args: &Value,
) -> Option<Result<Value, String>> {
    use std::sync::atomic::Ordering::Relaxed;
    if SERVE_OFF.load(Relaxed) {
        return None;
    }
    IN_FLIGHT.fetch_add(1, Relaxed);
    let result = serve_with_retry(program, repo, args).await;
    IN_FLIGHT.fetch_sub(1, Relaxed);
    result
}

async fn serve_with_retry(
    program: &std::path::Path,
    repo: &str,
    args: &Value,
) -> Option<Result<Value, String>> {
    use std::sync::atomic::Ordering::Relaxed;
    for _ in 0..2 {
        let kept = IDLE.lock().unwrap_or_else(|e| e.into_inner()).pop();
        let mut child = match kept {
            Some(c) => c,
            None => match start_serve(program) {
                Ok(c) => c,
                Err(_) => {
                    SERVE_OFF.store(true, Relaxed);
                    return None;
                }
            },
        };
        match serve_round(&mut child, repo, args).await {
            Ok(answer) => {
                let mut idle = IDLE.lock().unwrap_or_else(|e| e.into_inner());
                if idle.len() < IN_FLIGHT.load(Relaxed).max(1) {
                    idle.push(child);
                }
                return Some(Ok(answer));
            }
            Err(why) => {
                if !child.replied {
                    SERVE_OFF.store(true, Relaxed);
                    return None;
                }
                if why.contains("did not answer") {
                    return Some(Err(why));
                }
            }
        }
    }
    None
}
