//! Part of `Hub`, under `steer_end.rs`. Taking back an unread mid-turn steer in an Antigravity
//! (`agy acp`) chat before the model reads it.
//!
//! Leo, 2026-12-18: "ah!!! now in gemini you can't retract and edit the messages! but you shuold
//! be able to! the steer doesnt mean the model read it yet..."
//!
//! After #85502, `agy acp` steers mid-turn by accepting another `session/prompt` while a turn
//! runs, resolving the earlier prompt immediately and appending the new message to the cascade as
//! a queued user input step (`CORTEX_STEP_TYPE_USER_INPUT` with `CORTEX_STEP_STATUS_QUEUED`) until
//! the running tool call or step finishes. The same loopback HTTP language server port that
//! `antigravity_stop.rs` uses for `CancelCascadeInvocation` also serves
//! `GetCascadeTrajectorySteps` and `DeleteQueuedUserInputStep`:
//!
//! - While the step is still `CORTEX_STEP_STATUS_QUEUED`, `DeleteQueuedUserInputStep` deletes it
//!   before the model reads it and returns HTTP 200; acpmux detaches the open ACP prompt handle so
//!   the running turn stays open across the handoff, logs `steer_withdrawn`, and the composer
//!   restores the text and attachments for editing.
//! - Once the model has started reading the step (no longer `CORTEX_STEP_STATUS_QUEUED`, or
//!   `DeleteQueuedUserInputStep` refuses it), withdrawal returns `false` and the steer stays.

use super::super::cancel::antigravity_stop;
use super::*;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::oneshot;

/// Language server RPC that returns a conversation's trajectory steps.
const GET_STEPS: &str = "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps";
/// Language server RPC that deletes one unread queued user input step.
const DELETE_QUEUED_STEP: &str =
    "/exa.language_server_pb.LanguageServerService/DeleteQueuedUserInputStep";

/// End-to-end budget for probing steps and deleting a queued user input step on loopback HTTP.
const WITHDRAW_BUDGET: Duration = Duration::from_secs(5);
/// Cap on one `GetCascadeTrajectorySteps` HTTP reply (16 MiB).
const STEPS_RESPONSE_LIMIT: usize = 16 * 1024 * 1024;
/// Cap on one `DeleteQueuedUserInputStep` HTTP reply.
const DELETE_RESPONSE_LIMIT: usize = 16 * 1024;

type WithdrawSignal = oneshot::Sender<oneshot::Sender<()>>;
pub(super) type WithdrawRx = oneshot::Receiver<oneshot::Sender<()>>;

struct LiveSteer {
    wire_text: String,
    plain_text: String,
    withdrawing: bool,
    withdraw: Option<WithdrawSignal>,
}

/// Live Antigravity steers keyed by `(session_id, prompt_id)`, kept beside `Session` so
/// `session.rs` stays under its file-size budget (`c623aedb`).
static LIVE_STEERS: LazyLock<Mutex<HashMap<(String, String), LiveSteer>>> =
    LazyLock::new(Default::default);

fn live_steers() -> std::sync::MutexGuard<'static, HashMap<(String, String), LiveSteer>> {
    LIVE_STEERS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// RAII guard that keeps `(session_id, prompt_id)` registered in [`LIVE_STEERS`] while its
/// Antigravity steer waits and removes it when the steer settles or is dropped.
pub(super) struct LiveSteerGuard {
    key: (String, String),
}

impl Drop for LiveSteerGuard {
    fn drop(&mut self) {
        live_steers().remove(&self.key);
    }
}

/// Registers an in-flight Antigravity steer so `withdraw_antigravity_steer` can match its queued
/// step and notify `agent_prompt_hook` when `DeleteQueuedUserInputStep` succeeds.
pub(super) fn register(
    session_id: &str,
    prompt_id: &str,
    wire_text: String,
    plain_text: String,
) -> (LiveSteerGuard, WithdrawRx) {
    let (tx, rx) = oneshot::channel();
    let key = (session_id.to_owned(), prompt_id.to_owned());
    live_steers().insert(
        key.clone(),
        LiveSteer { wire_text, plain_text, withdrawing: false, withdraw: Some(tx) },
    );
    (LiveSteerGuard { key }, rx)
}

/// Resets `withdrawing` to `false` if a withdrawal attempt returns early or fails.
struct WithdrawingGuard {
    key: (String, String),
    armed: bool,
}

impl Drop for WithdrawingGuard {
    fn drop(&mut self) {
        if self.armed
            && let Some(entry) = live_steers().get_mut(&self.key)
        {
            entry.withdrawing = false;
        }
    }
}

impl Hub {
    /// Whether `session` can take back an unread mid-turn steer (`_acpmux/queue_edit` `withdraw`):
    /// Claude Code (`backgrounds_work`, via `cancel_async_message`) or an Antigravity chat that
    /// steers (`DeleteQueuedUserInputStep`).
    pub(in crate::hub) fn takes_steers_back(session: &Session) -> bool {
        session.backgrounds_work.load(Ordering::SeqCst)
            || (Self::may_stop_main_only(session) && session.steering.load(Ordering::SeqCst))
    }

    /// Withdraws unread Antigravity steer `prompt_id` by deleting its `CORTEX_STEP_STATUS_QUEUED`
    /// user input step on `agy`'s loopback HTTP language server, then signaling its waiting
    /// `steer_turn` to detach the handoff request and log `steer_withdrawn`.
    pub(in crate::hub) async fn withdraw_antigravity_steer(
        &self,
        session: &Arc<Session>,
        child: &ChildAgent,
        sid: &str,
        prompt_id: &str,
    ) -> bool {
        if child.translator.is_some() || !Self::may_stop_main_only(session) {
            return false;
        }
        let Some(pid) = child.pid else {
            return false;
        };
        let key = (session.id.clone(), prompt_id.to_owned());
        let (wire_text, plain_text) = {
            let mut map = live_steers();
            let Some(entry) = map.get_mut(&key) else {
                return false;
            };
            if entry.withdrawing || entry.withdraw.is_none() {
                return false;
            }
            entry.withdrawing = true;
            (entry.wire_text.clone(), entry.plain_text.clone())
        };
        let mut guard = WithdrawingGuard { key: key.clone(), armed: true };
        let waiting_count = session
            .steer_now
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .waiting
            .len();
        let run = async {
            let log_dirs = self.agy_log_dirs(session).await;
            delete_queued_step(log_dirs, pid, sid, &wire_text, &plain_text, waiting_count).await
        };
        let deleted = tokio::time::timeout(WITHDRAW_BUDGET, run).await;
        match deleted {
            Ok(Ok(step_index)) => {
                tracing::info!(
                    session = %session.id,
                    prompt = %prompt_id,
                    step_index,
                    "antigravity: withdrew unread queued steer"
                );
            }
            Ok(Err(why)) => {
                tracing::info!(
                    session = %session.id,
                    prompt = %prompt_id,
                    why,
                    "antigravity: steer was not withdrawn"
                );
                return false;
            }
            Err(_) => {
                tracing::info!(
                    session = %session.id,
                    prompt = %prompt_id,
                    "antigravity: steer withdrawal timed out"
                );
                return false;
            }
        }
        let signal = live_steers().get_mut(&key).and_then(|entry| entry.withdraw.take());
        let Some(signal) = signal else {
            return false;
        };
        guard.armed = false;
        let (ack_tx, ack_rx) = oneshot::channel();
        if signal.send(ack_tx).is_err() {
            return false;
        }
        tokio::time::timeout(WITHDRAW_BUDGET, ack_rx).await.is_ok_and(|res| res.is_ok())
    }
}

/// Queries `GetCascadeTrajectorySteps` for `cascade` on `pid`'s language server, finds the
/// matching `CORTEX_STEP_STATUS_QUEUED` user input step, and deletes it via
/// `DeleteQueuedUserInputStep`.
async fn delete_queued_step(
    log_dirs: Vec<std::path::PathBuf>,
    pid: u32,
    cascade: &str,
    wire_text: &str,
    plain_text: &str,
    waiting_count: usize,
) -> Result<usize, String> {
    let port =
        tokio::task::spawn_blocking(move || antigravity_stop::http_port_in_dirs(&log_dirs, pid))
            .await
            .ok()
            .flatten()
            .ok_or_else(|| format!("no language server port in agy's log for process {pid}"))?;
    let get_body = json!({"cascadeId": cascade}).to_string();
    let (status, body) = post_json(port, GET_STEPS, &get_body, STEPS_RESPONSE_LIMIT)
        .await
        .map_err(|e| format!("port {port} GetCascadeTrajectorySteps: {e}"))?;
    if status.as_deref() != Some("200") {
        return Err(format!(
            "port {port} GetCascadeTrajectorySteps returned {}",
            status.as_deref().unwrap_or("non-HTTP")
        ));
    }
    let parsed: Value = serde_json::from_slice(&body)
        .map_err(|e| format!("port {port} GetCascadeTrajectorySteps JSON: {e}"))?;
    let steps = parsed
        .get("steps")
        .and_then(Value::as_array)
        .ok_or_else(|| "GetCascadeTrajectorySteps returned no steps array".to_owned())?;
    let step_index = find_queued_user_input_step(steps, wire_text, plain_text, waiting_count)
        .ok_or_else(|| "no matching queued user input step (already read)".to_owned())?;
    let del_body = json!({"cascadeId": cascade, "stepIndex": step_index}).to_string();
    let (del_status, del_reply) =
        post_json(port, DELETE_QUEUED_STEP, &del_body, DELETE_RESPONSE_LIMIT)
            .await
            .map_err(|e| format!("port {port} DeleteQueuedUserInputStep: {e}"))?;
    if del_status.as_deref() != Some("200") {
        let snippet: String = String::from_utf8_lossy(&del_reply)
            .trim()
            .chars()
            .map(|c| if c == '\r' || c == '\n' { ' ' } else { c })
            .take(160)
            .collect();
        return Err(format!(
            "port {port} DeleteQueuedUserInputStep refused (HTTP {}): {snippet}",
            del_status.as_deref().unwrap_or("?")
        ));
    }
    Ok(step_index)
}

/// Whether a trajectory step is an unread queued user input step.
fn is_queued_user_input(step: &Value) -> bool {
    step.get("type").and_then(Value::as_str) == Some("CORTEX_STEP_TYPE_USER_INPUT")
        && step.get("status").and_then(Value::as_str) == Some("CORTEX_STEP_STATUS_QUEUED")
}

/// Extracts the user text from a `CORTEX_STEP_TYPE_USER_INPUT` step (`userInput.userResponse` or
/// joined `userInput.items[].text`).
fn step_user_text(step: &Value) -> String {
    let Some(ui) = step.get("userInput") else {
        return String::new();
    };
    if let Some(resp) = ui.get("userResponse").and_then(Value::as_str)
        && !resp.trim().is_empty()
    {
        return resp.to_owned();
    }
    let Some(items) = ui.get("items").and_then(Value::as_array) else {
        return String::new();
    };
    let mut parts = Vec::new();
    for item in items {
        if let Some(t) = item.get("text").and_then(Value::as_str)
            && !t.is_empty()
        {
            parts.push(t);
        }
    }
    parts.join("")
}

fn normalize_ws(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Finds the `stepIndex` of the queued user input step corresponding to `(wire_text, plain_text)`,
/// scanning newest to oldest:
/// 1. Exact trimmed match on `wire_text` or `plain_text` (when non-empty).
/// 2. Collapsed-whitespace match on `wire_text` or `plain_text` (when non-empty).
/// 3. If exactly one queued user input step exists and only one steer waits (`waiting_count <= 1`),
///    returns that sole queued step (covers attachment-only / media-only steers or formatted prompts).
pub(super) fn find_queued_user_input_step(
    steps: &[Value],
    wire_text: &str,
    plain_text: &str,
    waiting_count: usize,
) -> Option<usize> {
    let queued: Vec<(usize, String)> = steps
        .iter()
        .enumerate()
        .filter(|(_, s)| is_queued_user_input(s))
        .map(|(i, s)| (i, step_user_text(s)))
        .collect();
    if queued.is_empty() {
        return None;
    }
    let candidates: Vec<&str> =
        [wire_text.trim(), plain_text.trim()].into_iter().filter(|s| !s.is_empty()).collect();
    if !candidates.is_empty() {
        // Pass 1: exact trimmed text match, newest first.
        for &(idx, ref text) in queued.iter().rev() {
            let trimmed = text.trim();
            if candidates.contains(&trimmed) {
                return Some(idx);
            }
        }
        // Pass 2: collapsed whitespace match, newest first.
        let norm_candidates: Vec<String> = candidates.iter().map(|s| normalize_ws(s)).collect();
        for &(idx, ref text) in queued.iter().rev() {
            let norm = normalize_ws(text);
            if norm_candidates.iter().any(|c| c == &norm) {
                return Some(idx);
            }
        }
    }
    // Pass 3: unambiguous sole queued step (e.g. media-only steer or agy-reformatted items).
    if queued.len() == 1 && waiting_count <= 1 {
        return queued.first().map(|&(idx, _)| idx);
    }
    None
}

/// Sends a Connect JSON POST to `path` on `127.0.0.1:port` and returns `(status_code, body)`,
/// decoding `Transfer-Encoding: chunked` when present.
pub(super) async fn post_json(
    port: u16,
    path: &str,
    body: &str,
    limit: usize,
) -> std::io::Result<(Option<String>, Vec<u8>)> {
    let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await?;
    let request = format!(
        "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\n\
         Connect-Protocol-Version: 1\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).await?;
    let mut raw = Vec::with_capacity(1024);
    let mut buf = [0u8; 4096];
    while raw.len() < limit {
        let remaining = limit.saturating_sub(raw.len());
        let cap = remaining.min(buf.len());
        let Some(slice) = buf.get_mut(..cap) else {
            break;
        };
        let n = stream.read(slice).await?;
        if n == 0 {
            break;
        }
        if let Some(chunk) = slice.get(..n) {
            raw.extend_from_slice(chunk);
        }
    }
    let status = antigravity_stop::status_code(&raw);
    let Some((headers, body_bytes)) = antigravity_stop::split_headers_body(&raw) else {
        return Ok((status, Vec::new()));
    };
    let decoded = if is_chunked(headers) {
        decode_chunked(body_bytes)
            .ok_or_else(|| std::io::Error::other("malformed chunked HTTP body"))?
    } else {
        body_bytes.to_vec()
    };
    Ok((status, decoded))
}

fn is_chunked(headers: &[u8]) -> bool {
    String::from_utf8_lossy(headers).lines().skip(1).any(|line| {
        line.split_once(':').is_some_and(|(name, val)| {
            name.trim().eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
        })
    })
}

/// Decodes an HTTP/1.1 `Transfer-Encoding: chunked` body.
pub(super) fn decode_chunked(mut input: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    loop {
        let line_end = input.windows(2).position(|w| w == b"\r\n")?;
        let header = std::str::from_utf8(input.get(..line_end)?).ok()?;
        let size_str = header.split(';').next()?.trim();
        let size = usize::from_str_radix(size_str, 16).ok()?;
        input = input.get(line_end.saturating_add(2)..)?;
        if size == 0 {
            return Some(out);
        }
        let chunk = input.get(..size)?;
        out.extend_from_slice(chunk);
        input = input.get(size..)?;
        if !input.starts_with(b"\r\n") {
            return None;
        }
        input = input.get(2..)?;
    }
}

pub(super) type PendingAnswer =
    std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value, RpcError>> + Send>>;

const NO_HANDOFF_SEQ: u64 = u64::MAX;

pub(super) enum HandoffOutcome {
    Normal,
    WaitForNewer,
    PublishFinal(Value),
    PublishFallback(Value),
}

/// One turn's prompt-to-steer handoffs on an agent that answers the earlier prompt at once
/// ([`answers_earlier_prompt_early`]): the turn, the next prompt's number, the prompts not
/// answered yet, and the earlier prompt's `end_turn` kept for a turn that fails after it.
#[derive(Default)]
struct HandoffSteer {
    turn_id: String,
    next_gen: u64,
    live: std::collections::BTreeSet<u64>,
    fallback: Option<Value>,
}

/// Each chat's handoffs, by its acpmux session id, kept beside the chat's `Session` (only agy
/// chats ever hold one) and let go once no prompt of the turn waits and nothing is kept.
static HANDOFFS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, HandoffSteer>>,
> = std::sync::LazyLock::new(Default::default);

fn handoffs() -> std::sync::MutexGuard<'static, std::collections::HashMap<String, HandoffSteer>> {
    HANDOFFS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Lets go of chat `id`'s handoffs once no prompt waits and nothing is kept.
fn release_idle(all: &mut std::collections::HashMap<String, HandoffSteer>, id: &str) {
    if all.get(id).is_some_and(|h| h.live.is_empty() && h.fallback.is_none()) {
        all.remove(id);
    }
}

fn finish_handoff(
    session_id: &str,
    turn_id: &str,
    g: u64,
    answer: &Result<Value, RpcError>,
) -> HandoffOutcome {
    if g == NO_HANDOFF_SEQ {
        return HandoffOutcome::Normal;
    }
    let mut all = handoffs();
    let Some(h) = all.get_mut(session_id).filter(|h| h.turn_id == turn_id) else {
        return HandoffOutcome::Normal;
    };
    h.live.remove(&g);
    let has_newer = h.live.iter().any(|&other| other > g);
    let outcome = if has_newer
        && let Ok(value) = answer
        && value.get("stopReason").and_then(Value::as_str) == Some("end_turn")
    {
        h.fallback = Some(value.clone());
        HandoffOutcome::WaitForNewer
    } else if !has_newer && h.live.is_empty() {
        if let Ok(value) = answer
            && super::ends_turn(value)
            && h.fallback.take().is_some()
        {
            HandoffOutcome::PublishFinal(value.clone())
        } else if answer.is_err()
            && let Some(fallback) = h.fallback.take()
        {
            HandoffOutcome::PublishFallback(fallback)
        } else {
            HandoffOutcome::Normal
        }
    } else {
        HandoffOutcome::Normal
    };
    release_idle(&mut all, session_id);
    outcome
}

fn drop_handoff(session: &Session, turn_id: &str, g: u64) {
    if g == NO_HANDOFF_SEQ {
        return;
    }
    let fallback = {
        let mut all = handoffs();
        let Some(h) = all.get_mut(&session.id).filter(|h| h.turn_id == turn_id) else {
            return;
        };
        h.live.remove(&g);
        let fallback = if h.live.is_empty() { h.fallback.take() } else { None };
        release_idle(&mut all, &session.id);
        fallback
    };
    if let Some(fallback) = fallback {
        session.steer_end.send_replace(Some((turn_id.to_owned(), fallback)));
    }
}

pub(super) struct HandoffSlot<'a> {
    session: &'a Session,
    turn_id: &'a str,
    seq: std::sync::atomic::AtomicU64,
}

impl<'a> HandoffSlot<'a> {
    pub(super) fn new(session: &'a Session, turn_id: &'a str) -> Self {
        Self { session, turn_id, seq: std::sync::atomic::AtomicU64::new(NO_HANDOFF_SEQ) }
    }

    pub(super) fn enter(&self, steer: bool) {
        let mut all = handoffs();
        let g = if !steer {
            let h = all.entry(self.session.id.clone()).or_default();
            h.turn_id.clear();
            h.turn_id.push_str(self.turn_id);
            h.next_gen = 1;
            h.live.clear();
            h.live.insert(0);
            h.fallback = None;
            0
        } else if let Some(h) = all.get_mut(&self.session.id)
            && h.turn_id == self.turn_id
        {
            let g = h.next_gen;
            h.next_gen = g.saturating_add(1);
            h.live.insert(g);
            g
        } else {
            return;
        };
        self.seq.store(g, std::sync::atomic::Ordering::SeqCst);
    }

    pub(super) fn finish(&self, answer: &Result<Value, RpcError>) -> HandoffOutcome {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        finish_handoff(&self.session.id, self.turn_id, g, answer)
    }

    /// Transfers ownership of this live slot to an [`OwnedHandoffSlot`] so a withdrawn Antigravity
    /// steer can detach its open `session/prompt` request without closing the running turn early.
    pub(super) fn into_owned(&self, session: Arc<Session>, turn_id: String) -> OwnedHandoffSlot {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        OwnedHandoffSlot { session, turn_id, seq: std::sync::atomic::AtomicU64::new(g) }
    }
}

impl Drop for HandoffSlot<'_> {
    fn drop(&mut self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        drop_handoff(self.session, self.turn_id, g);
    }
}

pub(super) struct OwnedHandoffSlot {
    session: Arc<Session>,
    turn_id: String,
    seq: std::sync::atomic::AtomicU64,
}

impl OwnedHandoffSlot {
    pub(super) fn finish(&self, answer: &Result<Value, RpcError>) -> HandoffOutcome {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        finish_handoff(&self.session.id, &self.turn_id, g, answer)
    }

    /// Disarms the slot when the turn was already settled externally (e.g. Stop), without
    /// publishing a stale `end_turn` fallback over `cancelled`.
    fn disarm(&self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        if g == NO_HANDOFF_SEQ {
            return;
        }
        let mut all = handoffs();
        if let Some(h) = all.get_mut(&self.session.id).filter(|h| h.turn_id == self.turn_id) {
            h.live.remove(&g);
            if h.live.is_empty() {
                h.fallback = None;
            }
            release_idle(&mut all, &self.session.id);
        }
    }
}

impl Drop for OwnedHandoffSlot {
    fn drop(&mut self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        drop_handoff(&self.session, &self.turn_id, g);
    }
}

/// Keeps a withdrawn Antigravity steer's open ACP `session/prompt` request alive until the
/// underlying turn ends (or a newer steer takes over, or Stop settles the turn), publishing the
/// turn's final answer to `session.steer_end` so the base prompt closes cleanly.
pub(super) fn spawn_detached_handoff(
    scope: &cmux_scope::Scope,
    session: Arc<Session>,
    turn_id: String,
    mut pending: PendingAnswer,
    slot: OwnedHandoffSlot,
) {
    scope.spawn_until_cancelled("antigravity-steer-handoff", async move {
        let mut ended = session.steer_end.subscribe();
        let settles = |turn: &str| turn == turn_id || Hub::succeeds(&session, &turn_id, turn);
        loop {
            tokio::select! {
                answer = &mut pending => {
                    match slot.finish(&answer) {
                        HandoffOutcome::PublishFinal(value) => {
                            session.steer_end.send_replace(Some((turn_id, value)));
                        }
                        HandoffOutcome::PublishFallback(fallback) => {
                            session.steer_end.send_replace(Some((turn_id, fallback)));
                        }
                        HandoffOutcome::Normal => {
                            if let Ok(value) = answer && super::ends_turn(&value) {
                                session.steer_end.send_replace(Some((turn_id, value)));
                            }
                        }
                        HandoffOutcome::WaitForNewer => {}
                    }
                    return;
                }
                changed = ended.changed() => {
                    if changed.is_err() {
                        slot.disarm();
                        return;
                    }
                    if let Some((turn, _)) = ended.borrow_and_update().clone()
                        && settles(&turn)
                    {
                        slot.disarm();
                        return;
                    }
                }
            }
        }
    });
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_steer_tests.rs"]
mod tests;
