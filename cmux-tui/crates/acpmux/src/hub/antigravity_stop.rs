//! Part of `Hub`, under `cancel.rs`. An Antigravity chat's Stop stops only its main agent.
//!
//! Leo, 2026-12-10: "gemini agy: acpmux send and stop stops subagents. we can just stop the main
//! one instead of stopping subagents".
//!
//! `agy acp` answers ACP `session/cancel` with `ForceStopCascadeTree`: the chat's conversation and
//! every subagent under it are cancelled, their background tasks killed. Its log says so, one line
//! per conversation: "Cancel requested for cascade <id> (kill_background_tasks=true)". So a Stop,
//! a Send now (which stops the running turn) and acpmux's own end of a turn it reads as stalled
//! (`stalled_turn.rs`: agy waiting on its subagents sends nothing), each meant for the main
//! agent's turn, also ended every subagent it had started (a probe with a real agy: a subagent's heartbeat file
//! stopped growing at the cancel).
//!
//! The language server inside the same `agy` process also takes `CancelCascadeInvocation` for one
//! conversation, with `killBackgroundTasks: false`: the main agent's step ends, and its subagents
//! and background commands run on and report back to it (same probe: the heartbeat kept growing,
//! and the next prompt was answered). So an Antigravity chat's interrupt goes there first
//! ([`Hub::cancel_main_only`]). The language server's loopback HTTP port is the one agy wrote in
//! its own log for the agent's process (`<store>/log/acp-server-<time>-<pid>.log`, "Language
//! server listening on random port at N for HTTP"); no process is inspected. Only when that call
//! is not answered 200 (an `agy` without it, a hosted agent with no pid here, no log) does the
//! agent get `session/cancel`, as before.
//!
//! agy can leave the stopped prompt open while its subagents run; the Stop's escalation then ends
//! acpmux's turn itself and keeps the process (`cancel.rs`, `stop_escalated` step `spared`, reason
//! `main_only`), so the subagents are never ended by a restart either. agy answers the old prompt
//! when the next one arrives.

use super::*;
use std::io::Read as _;
use std::path::Path;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// The language server's call that cancels one conversation, not its tree.
const CANCEL_ONE: &str = "/exa.language_server_pb.LanguageServerService/CancelCascadeInvocation";

/// The whole main-only cancel, log read included: past it the agent gets `session/cancel`.
// timeout: past it the Stop falls back to ACP session/cancel, as before.
const MAIN_ONLY_BUDGET: Duration = Duration::from_secs(3);

/// How much of agy's log is read for the port: it is written in the log's first lines.
const LOG_HEAD: u64 = 256 * 1024;

/// Maximum bytes read from a non-200 language server reply (for Connect error details).
const RESPONSE_LIMIT: usize = 4 * 1024;

#[derive(Debug, PartialEq, Eq)]
enum CancelReply {
    Accepted,
    AlreadyCanceling,
    Refused(String),
}

#[derive(Debug, PartialEq, Eq)]
enum MainOnlyOutcome {
    Stopped(u16),
    AlreadyCanceling(u16),
}

impl Hub {
    /// For an Antigravity chat's agent: cancel only its main conversation `sid`, sparing its
    /// subagents and background commands. True when agy took it (or reports the executor is
    /// already canceling); false for any other harness, and when it could not be reached, so
    /// the caller sends `session/cancel` as before.
    pub(in crate::hub) async fn cancel_main_only(
        &self,
        session: &Session,
        child: &ChildAgent,
        sid: &str,
    ) -> bool {
        if child.translator.is_some() || !Self::may_stop_main_only(session) {
            return false;
        }
        let Some(pid) = child.pid else { return false };
        let run = async {
            let log_dirs = self.agy_log_dirs(session).await;
            cancel_one(log_dirs, pid, sid).await
        };
        match tokio::time::timeout(MAIN_ONLY_BUDGET, run).await {
            Ok(Ok(MainOnlyOutcome::Stopped(port))) => {
                tracing::info!(session = %session.id, port, "antigravity: stopped the main agent only; its subagents run on");
                true
            }
            Ok(Ok(MainOnlyOutcome::AlreadyCanceling(port))) => {
                tracing::info!(session = %session.id, port, "antigravity: main agent is already canceling; its subagents run on");
                true
            }
            Ok(Err(why)) => {
                tracing::info!(session = %session.id, why, "antigravity: no main-only stop; sending session/cancel");
                false
            }
            Err(_) => {
                tracing::info!(session = %session.id, "antigravity: the main-only stop did not answer; sending session/cancel");
                false
            }
        }
    }
}

impl Hub {
    /// Whether `session` is an Antigravity chat, whose interrupt may stop only its main agent
    /// ([`Hub::cancel_main_only`]).
    pub(in crate::hub) fn may_stop_main_only(session: &Session) -> bool {
        session.read_meta(super::super::stream::is_antigravity_meta)
    }
}

impl Hub {
    /// Candidate log folders (`<store>/log`) for an Antigravity session, ordered with any
    /// isolated-`HOME` store from the session's spawn profile before the default store.
    pub(in crate::hub) async fn agy_log_dirs(&self, session: &Session) -> Vec<std::path::PathBuf> {
        let homes = self.antigravity_homes_for(session).await;
        log_dirs_from_homes(homes)
    }
}

/// Maps candidate Antigravity stores (`<store>`) to their log folders (`<store>/log`).
fn log_dirs_from_homes(homes: Vec<std::path::PathBuf>) -> Vec<std::path::PathBuf> {
    let dirs: Vec<std::path::PathBuf> = homes.into_iter().map(|home| home.join("log")).collect();
    #[cfg(test)]
    if let Some(dir) = AGY_LOGS_FOR_TEST.lock().unwrap_or_else(|e| e.into_inner()).clone()
        && !dirs.contains(&dir)
    {
        let mut dirs = dirs;
        dirs.push(dir);
        return dirs;
    }
    dirs
}

/// The log folder a test's stand-in agy writes to, in place of the person's store.
// test-hook-allow: holds no hook; a path every test that sets it sets to the same per-process folder (get_or_insert), and none clears it
#[cfg(test)]
pub(in crate::hub) static AGY_LOGS_FOR_TEST: std::sync::Mutex<Option<std::path::PathBuf>> =
    std::sync::Mutex::new(None);

/// `CancelCascadeInvocation` for conversation `cascade` on the language server of agy process
/// `pid`, whose log is in one of `log_dirs`; the port that took it.
async fn cancel_one(
    log_dirs: Vec<std::path::PathBuf>,
    pid: u32,
    cascade: &str,
) -> Result<MainOnlyOutcome, String> {
    let port = tokio::task::spawn_blocking(move || http_port_in_dirs(&log_dirs, pid))
        .await
        .ok()
        .flatten()
        .ok_or_else(|| format!("no language server port in agy's log for process {pid}"))?;
    let body = json!({"cascadeId": cascade, "killBackgroundTasks": false}).to_string();
    match post(port, &body).await {
        Ok(CancelReply::Accepted) => Ok(MainOnlyOutcome::Stopped(port)),
        Ok(CancelReply::AlreadyCanceling) => Ok(MainOnlyOutcome::AlreadyCanceling(port)),
        Ok(CancelReply::Refused(detail)) => {
            Err(format!("port {port} refused the cancel ({detail})"))
        }
        Err(e) => Err(format!("port {port}: {e}")),
    }
}

/// The HTTP port in the newest `acp-server-<time>-<pid>.log` across candidate `log_dirs`,
/// returning the first folder that holds a matching log with an HTTP port.
pub(in crate::hub) fn http_port_in_dirs(log_dirs: &[std::path::PathBuf], pid: u32) -> Option<u16> {
    log_dirs.iter().find_map(|dir| http_port(dir, pid))
}

/// The HTTP port in the newest `acp-server-<time>-<pid>.log` in `logs`.
fn http_port(logs: &Path, pid: u32) -> Option<u16> {
    let suffix = format!("-{pid}.log");
    let newest = std::fs::read_dir(logs)
        .ok()?
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|name| name.starts_with("acp-server-") && name.ends_with(&suffix))
        .max()?;
    let mut head = Vec::new();
    std::fs::File::open(logs.join(newest)).ok()?.take(LOG_HEAD).read_to_end(&mut head).ok()?;
    port_in_log(&String::from_utf8_lossy(&head))
}

/// The last port a "listening on random port at N for HTTP" line of agy's log names.
fn port_in_log(text: &str) -> Option<u16> {
    text.lines()
        .filter_map(|line| {
            let (_, rest) = line.split_once("listening on random port at ")?;
            rest.trim_end().strip_suffix(" for HTTP")?.trim().parse().ok()
        })
        .next_back()
}

/// Sends a Connect JSON POST of `body` to [`CANCEL_ONE`] on `127.0.0.1:port` and classifies the
/// reply. A 200 status returns as soon as its status line arrives; a non-200 reply reads the
/// bounded response body so Connect's "executor is already canceling" precondition is recognized
/// instead of falling back to `session/cancel` (`ForceStopCascadeTree`).
async fn post(port: u16, body: &str) -> std::io::Result<CancelReply> {
    let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await?;
    let request = format!(
        "POST {CANCEL_ONE} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\n\
         Connect-Protocol-Version: 1\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).await?;
    let mut raw = Vec::with_capacity(256);
    let mut buf = [0u8; 512];
    while raw.len() < RESPONSE_LIMIT {
        let remaining = RESPONSE_LIMIT.saturating_sub(raw.len());
        let cap = remaining.min(buf.len());
        let Some(slice) = buf.get_mut(..cap) else { break };
        let n = stream.read(slice).await?;
        if n == 0 {
            break;
        }
        if let Some(chunk) = slice.get(..n) {
            raw.extend_from_slice(chunk);
        }
        if raw.contains(&b'\n') && answered_ok(&raw) {
            return Ok(CancelReply::Accepted);
        }
        if response_complete(&raw) {
            break;
        }
    }
    Ok(parse_reply(&raw))
}

/// Splits an HTTP message into `(headers, body)` at the first `\r\n\r\n` or `\n\n`.
pub(in crate::hub) fn split_headers_body(raw: &[u8]) -> Option<(&[u8], &[u8])> {
    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
        return Some((raw.get(..pos)?, raw.get(pos.saturating_add(4)..)?));
    }
    if let Some(pos) = raw.windows(2).position(|w| w == b"\n\n") {
        return Some((raw.get(..pos)?, raw.get(pos.saturating_add(2)..)?));
    }
    None
}

/// Whether `raw` holds a complete HTTP header section and either its declared `Content-Length`
/// body bytes or a terminating chunk (`0\r\n\r\n` / `0\n\n`) for `Transfer-Encoding: chunked`.
fn response_complete(raw: &[u8]) -> bool {
    let Some((headers, body)) = split_headers_body(raw) else {
        return false;
    };
    let text = String::from_utf8_lossy(headers);
    let mut chunked = false;
    for line in text.lines().skip(1) {
        if let Some((name, val)) = line.split_once(':') {
            let name = name.trim();
            if name.eq_ignore_ascii_case("content-length")
                && let Ok(declared) = val.trim().parse::<usize>()
            {
                return body.len() >= declared;
            }
            if name.eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
            {
                chunked = true;
            }
        }
    }
    chunked && (body.ends_with(b"0\r\n\r\n") || body.ends_with(b"0\n\n"))
}

/// Extracts the HTTP status code from the first line when it begins with `HTTP/`.
pub(in crate::hub) fn status_code(head: &[u8]) -> Option<String> {
    let line = head.split(|&b| b == b'\n').next()?;
    let mut words = line.split(|&b| b == b' ');
    if words.next().is_some_and(|v| v.starts_with(b"HTTP/")) {
        words.next().map(|code| String::from_utf8_lossy(code).trim().to_owned())
    } else {
        None
    }
}

/// Whether an HTTP answer's status line says 200.
fn answered_ok(head: &[u8]) -> bool {
    status_code(head).as_deref() == Some("200")
}

fn parse_reply(raw: &[u8]) -> CancelReply {
    let status = status_code(raw);
    if status.as_deref() == Some("200") {
        return CancelReply::Accepted;
    }
    let body = split_headers_body(raw).map(|(_, b)| b).unwrap_or_default();
    let body_text = String::from_utf8_lossy(body);
    let lower = body_text.to_ascii_lowercase();
    if matches!(status.as_deref(), Some("400" | "409" | "412"))
        && (lower.contains("already canceling") || lower.contains("already cancelling"))
    {
        return CancelReply::AlreadyCanceling;
    }
    let snippet: String = body_text
        .trim()
        .chars()
        .map(|c| if c == '\r' || c == '\n' { ' ' } else { c })
        .take(160)
        .collect();
    let detail = match (status, snippet.is_empty()) {
        (Some(code), false) => format!("HTTP {code}: {snippet}"),
        (Some(code), true) => format!("HTTP {code}"),
        (None, false) => snippet,
        (None, true) => "empty or non-HTTP reply".to_owned(),
    };
    CancelReply::Refused(detail)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_stop_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_stop_hub_tests.rs"]
mod hub_tests;
