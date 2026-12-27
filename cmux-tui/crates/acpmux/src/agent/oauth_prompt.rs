//! Detects interactive OAuth authorization prompts written to a headless ACP child's stdout.
//!
//! Some CLIs (for example Gemini CLI under `NO_BROWSER=true` when cached credentials are missing,
//! expired, or rejected) fall back to a readline OAuth code prompt on stdout instead of answering
//! JSON-RPC with an auth error. Left alone, `acpmux` treats every line as malformed JSON, feeds
//! `initialize` JSON-RPC into stdin as the "authorization code", and hangs until the 50-60 s probe
//! timeout (which then triggers transient retries). Failing fast turns the hang into an immediate
//! sign-in refusal.

use super::{AGENT_CLOSED, ChildAgent, Inbound, Pending, StderrPipe};
use crate::rpc::RpcError;
use std::sync::Arc;
use tokio::sync::Mutex;

const PROMPT_MARKERS: &[&str] = &[
    "please visit the following url to authorize",
    "enter the authorization code:",
    "enter authorization code:",
    "paste the authorization code",
    "visit the following url to authenticate",
];

/// Whether a non-JSON stdout `line` from an ACP child is an interactive OAuth prompt waiting for
/// human input on stdin.
pub(super) fn detect(line: &str) -> bool {
    let clean = crate::cli::cli_agent::strip_ansi(line);
    let lower = clean.to_ascii_lowercase();
    PROMPT_MARKERS.iter().any(|marker| lower.contains(marker))
}

/// Clean JSON-RPC auth error for a headless ACP child that printed an interactive OAuth prompt.
/// Worded so `recovery::probe_needs_person` and `recovery::probe_wants_sign_in` classify it as a
/// sign-in refusal (no transient retry loop, picker offers Sign In).
pub(super) fn auth_error(agent: &str) -> RpcError {
    let message = if agent == "gemini" {
        "Authentication required: Gemini CLI is not signed in (prompted for interactive OAuth \
         authorization). Run `gemini` and sign in with Google."
            .to_owned()
    } else {
        format!(
            "Authentication required: {agent} is not signed in (prompted for interactive OAuth \
             authorization). Sign in from an interactive terminal."
        )
    };
    RpcError::new(-32000, message)
}

/// Handles a non-JSON line on a direct ACP child's stdout: forwards it to `inbound`, and if it is
/// an interactive OAuth prompt, fails every pending/future request immediately, kills the child
/// process group, and returns `true` so the stdout reader stops without feeding JSON-RPC to stdin.
pub(super) async fn handle_bad_line(
    agent: &ChildAgent,
    pending: &Arc<Mutex<Pending>>,
    inbound: &tokio::sync::mpsc::Sender<Inbound>,
    err: &RpcError,
    line: &str,
) -> bool {
    let _ = inbound
        .send(Inbound::Stderr(
            format!("[non-json stdout] {line}"),
            None,
            Some((agent.generation, StderrPipe::Stdout)),
        ))
        .await;
    if !detect(line) {
        tracing::warn!(agent = %agent.name, "bad line from agent: {err}: {line}");
        return false;
    }
    let auth = auth_error(&agent.name);
    tracing::warn!(
        agent = %agent.name,
        "agent prompted for interactive OAuth on stdout; failing fast"
    );
    let mut p = pending.lock().await;
    p.terminal_error = Some(auth.clone());
    for (_, tx) in p.map.drain() {
        let _ = tx.send(Err(auth.clone()));
    }
    drop(p);
    #[cfg(unix)]
    if let Some(pg) = agent.pid {
        unsafe {
            libc::killpg(pg as i32, libc::SIGKILL);
        }
    }
    #[cfg(windows)]
    agent.kill_job();
    true
}

impl Pending {
    /// Fails every open request with `terminal_error` if one was recorded, else `AGENT_CLOSED`.
    pub(super) fn drain_closed(&mut self) {
        let err = self.terminal_error.clone().unwrap_or_else(|| RpcError::internal(AGENT_CLOSED));
        for (_, tx) in self.map.drain() {
            let _ = tx.send(Err(err.clone()));
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn detects_ansi_wrapped_gemini_oauth_prompts_and_ignores_normal_output() {
        assert!(detect(
            "\x1b[?1049h\x1b[2J\x1b[H\x1b[?1006l\x1b[?1002l\x1b[<u\x1b[?7hPlease visit the following URL to authorize the application:"
        ));
        assert!(detect(
            "\x1b[1G\x1b[0JEnter the authorization code: \x1b[31G{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"initialize\"}"
        ));
        assert!(detect("Please visit the following URL to authorize the application:"));
        assert!(detect("Paste the authorization code here:"));
        assert!(!detect("Loading configuration..."));
        assert!(!detect("https://accounts.google.com/o/oauth2/v2/auth?client_id=123"));
    }

    #[test]
    fn auth_error_classifies_as_sign_in_without_transient_retries() {
        for agent in ["gemini", "custom-acp"] {
            let err = auth_error(agent);
            assert_eq!(err.code, -32000);
            let text = err.to_string();
            assert!(crate::recovery::probe_needs_person(&text), "{agent}: {text}");
            assert!(crate::recovery::probe_wants_sign_in(&text), "{agent}: {text}");
        }
    }
}
