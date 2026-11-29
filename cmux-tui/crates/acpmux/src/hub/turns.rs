//! Part of `Hub`; see `hub/mod.rs`.

use super::auto_resume::RefusedRules;
use super::exit_reason::explains_exit;
use super::inbox::Route;
use super::transcript::REPLAY_CHARS;
use super::*;
use crate::close_why::{CloseActor, CloseRecord, CloseWhy};
use std::sync::atomic::Ordering;
use std::time::Duration;

use super::message_events::{
    embed_message_context, ensure_message_provenance, keep_message, message_context,
    name_kept_message, name_message, record_message_context,
};

mod admitted;
mod agent_blocks;
mod close;
mod controls;
mod finish;
mod prompt_entry;

pub(super) use agent_blocks::agent_blocks;

/// A prompt not written to its agent: a Stop came while its model-sized copies were made, or
/// while its agent started.
pub(super) fn stopped_before_prompt() -> RpcError {
    RpcError::new(-32000, "the turn was stopped before this prompt reached the agent")
        .with_data(json!({"reason": "stopped"}))
}

/// Whether `e` is [`stopped_before_prompt`]: the turn it ends is the Stop's, cancelled, not failed.
fn is_stopped_before_prompt(e: &RpcError) -> bool {
    e.data.as_ref().is_some_and(|d| d.get("reason").and_then(Value::as_str) == Some("stopped"))
}

/// What a turn a Stop ended before its prompt reached the agent answers in its `turn_result`.
fn stopped_answer() -> Value {
    json!({"stopReason": "cancelled"})
}

/// The project's folder of PDFs saved for agents, `<cwd>/.cmux/attachments` (it holds one folder
/// per chat and a `.gitignore`).
fn pdf_attachments_root(cwd: &Path) -> PathBuf {
    cwd.join(".cmux").join("attachments")
}

/// Session `id`'s folder of PDFs under `root` (`<cwd>/.cmux/attachments`); none for an id that is
/// not one plain path component.
fn pdf_attachments_dir(root: &Path, id: &str) -> Option<PathBuf> {
    let plain =
        !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    plain.then(|| root.join(id))
}

/// Deletes the PDFs session `id` saved in its project (`acp_prompt_blocks`): the chat was
/// deleted. They were never removed, so every PDF sent to a deleted chat stayed in the project.
/// Never follows a symlink (`remove_dir_all` removes the link). Blocking: run it off the runtime.
pub(super) fn remove_pdf_attachments(cwd: &Path, id: &str) {
    let Some(dir) = pdf_attachments_dir(&pdf_attachments_root(cwd), id) else {
        return;
    };
    match crate::home_fs::remove_dir_all(&dir) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => tracing::warn!(session = id, "PDF attachments not deleted: {e}"),
    }
}

/// ACP v1 does not define a `document` content block. Claude's translator can
/// turn our internal document block into Anthropic's native document. Strict
/// ACP adapters (including Codex) instead get a stable workspace file and a
/// resource link, plus a short note telling the agent where to open it.
pub(super) fn acp_prompt_blocks(
    session: &Session,
    blocks: &[Value],
) -> Result<Vec<Value>, RpcError> {
    let is_claude = session.read_meta(|m| m.family.clone()).as_deref() == Some("claude");
    let mut out = Vec::with_capacity(blocks.len());
    for block in blocks {
        if block.get("type").and_then(Value::as_str) != Some("document") || is_claude {
            out.push(block.clone());
            continue;
        }
        let name = block.get("name").and_then(Value::as_str).unwrap_or("document.pdf");
        let safe_name: String = name
            .chars()
            .map(
                |c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' },
            )
            .collect();
        let safe_name = if safe_name.is_empty() { "document.pdf" } else { &safe_name };
        let root = pdf_attachments_root(&session.read_meta(|m| m.cwd.clone()));
        // The chat's own folder, so deleting the chat deletes its PDFs (`remove_pdf_attachments`).
        let dir = pdf_attachments_dir(&root, &session.id).ok_or_else(|| {
            RpcError::internal("cannot create PDF attachment directory: bad session id")
        })?;
        crate::home_fs::create_dirs(&dir).map_err(|e| {
            RpcError::internal(format!("cannot create PDF attachment directory: {e}"))
        })?;
        // The folder sits in the user's project; keep it out of their commits.
        let ignore = root.join(".gitignore");
        if !ignore.exists() {
            let _ = crate::home_fs::write(&ignore, "*\n");
        }
        let path = dir.join(format!("{}-{safe_name}", uuid::Uuid::now_v7()));
        let encoded = block.get("data").and_then(Value::as_str).unwrap_or("");
        use base64::Engine;
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(|e| RpcError::invalid_params(format!("invalid PDF attachment: {e}")))?;
        crate::home_fs::write(&path, bytes)
            .map_err(|e| RpcError::internal(format!("cannot save PDF attachment: {e}")))?;
        let uri = file_uri(&path);
        out.push(json!({
            "type": "text",
            "text": format!("PDF attachment saved at {}; open it with your tools.", path.display())
        }));
        out.push(json!({
            "type": "resource_link",
            "uri": uri,
            "name": name,
            "mimeType": "application/pdf"
        }));
    }
    Ok(out)
}

/// The turn a pending run of `prompt_id` was given on `session`, and whether it still waits in
/// the queue: the queued prompt's, or the running turn's. None while that run has not been
/// accepted (its agent still starts, a check still runs, also one after its turn shows: a
/// Cloud turn's claim can still refuse it), or between its leaving the queue and its turn's
/// start.
fn pending_turn(session: &Session, prompt_id: &str) -> Option<(String, bool)> {
    let queued = {
        let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        queue.iter().find(|q| q.prompt_id == prompt_id).map(|q| (q.turn_id.clone(), true))
    };
    queued.or_else(|| {
        let turn = session.turn.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        turn.as_ref()
            .filter(|t| t.prompt_id == prompt_id && t.accepted)
            .map(|t| (t.turn_id.clone(), false))
    })
}

/// How many recent first-run acceptances a session keeps for resends (`Session::accepted_prompts`).
pub(super) const KEPT_ACCEPTS: usize = 512;

fn outcome_token(outcome: &PromptOutcome) -> usize {
    Arc::as_ptr(outcome) as usize
}

/// Return the existing outcome, or create a new attempt and retire any receipt for an
/// older attempt with the same client id. The ledger is bounded and can forget a completed
/// outcome while the larger acceptance cache still remembers it; leaving that receipt live
/// would make a new attempt look like a duplicate of the old one.
fn begin_outcome(
    session: &Session,
    prompt_id: &str,
) -> Result<PromptOutcome, (usize, tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>)> {
    let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
    match ledger.iter().find(|(id, _)| id == prompt_id) {
        Some((_, outcome)) => Err((outcome_token(outcome), outcome.subscribe())),
        None => {
            // A pending outcome cannot be pruned, so this only retires a receipt whose
            // original outcome is already complete.
            session
                .accepted_prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|(id, _, _)| id != prompt_id);
            session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner()).remove(prompt_id);
            let outcome = Arc::new(tokio::sync::watch::channel(None).0);
            ledger.push_back((prompt_id.to_owned(), outcome.clone()));
            Ok(outcome)
        }
    }
}

/// Keeps the acceptance `v` of client prompt id `prompt_id`'s first run, for a resend of it.
fn keep_acceptance(session: &Session, prompt_id: &str, v: &Value) {
    let Some((token, pending)) = session
        .prompts
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|(id, _)| id == prompt_id)
        .map(|(_, outcome)| (outcome_token(outcome), outcome.borrow().is_none()))
    else {
        return;
    };
    if pending {
        session
            .pending_acceptances
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(prompt_id.to_owned(), (token, v.clone()));
    } else {
        session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner()).remove(prompt_id);
    }
    {
        let mut kept = session.accepted_prompts.lock().unwrap_or_else(|e| e.into_inner());
        kept.retain(|(id, _, _)| id != prompt_id);
        kept.push_back((prompt_id.to_owned(), token, v.clone()));
        while kept.len() > KEPT_ACCEPTS {
            kept.pop_front();
        }
    }
    session.accepted_seq.send_modify(|n| *n = n.wrapping_add(1));
}

/// Release the overflow receipt once its prompt outcome settles. The token check keeps a late
/// completion from deleting a newer attempt with the same client prompt id.
pub(super) fn release_acceptance(session: &Session, prompt_id: &str, outcome: &PromptOutcome) {
    let token = outcome_token(outcome);
    let mut pending = session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner());
    if pending.get(prompt_id).is_some_and(|(kept, _)| *kept == token) {
        pending.remove(prompt_id);
    }
}

/// The acceptance a resend of `prompt_id` answers with: the first run's own (kept as it was
/// accepted), or its place in the queue or its turn (a prompt restored after a restart, accepted
/// by an earlier daemon). Waits while the first run is neither accepted nor ended; None once it
/// ended unaccepted (refused before it was taken: its answer says why).
async fn first_acceptance(
    session: &Session,
    prompt_id: &str,
    token: usize,
    first: &mut tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>,
) -> Option<Value> {
    let mut seq = session.accepted_seq.subscribe();
    loop {
        seq.borrow_and_update();
        let kept = {
            let _ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
            let kept = session
                .accepted_prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .rev()
                .find(|(id, kept_token, _)| id == prompt_id && *kept_token == token)
                .map(|(_, _, v)| v.clone());
            kept.or_else(|| {
                session
                    .pending_acceptances
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(prompt_id)
                    .filter(|(pending_token, _)| *pending_token == token)
                    .map(|(_, v)| v.clone())
            })
        };
        if kept.is_some() {
            return kept;
        }
        if let Some((turn, queued)) = pending_turn(session, prompt_id) {
            return Some(json!({"turnId": turn, "queued": queued}));
        }
        if first.borrow().is_some() {
            return None;
        }
        tokio::select! {
            changed = first.changed() => if changed.is_err() { return None },
            _ = seq.changed() => {}
        }
    }
}

/// A `file://` URI for the saved file, percent-encoded so a project folder with
/// spaces or non-ASCII letters still names a valid link (and a Windows path
/// gets its drive form).
fn file_uri(path: &std::path::Path) -> String {
    reqwest::Url::from_file_path(path)
        .map(String::from)
        .unwrap_or_else(|()| format!("file://{}", path.display()))
}

impl Hub {
    // --------------------------------------------------------------- turns

    pub(super) async fn run_prompt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: Vec<Value>,
        client: &str,
        steer: bool,
        opts: PromptOptions,
    ) -> Result<Value, RpcError> {
        // The agent messages that go in with this one (`digest.rs`) answer with its answer, or
        // wait again when it failed.
        let joined = super::digest::DigestTurn::default();
        // On the heap: a prompt's whole turn is a large future, and a caller that awaits it in
        // place (a test, `steer_queued`'s steer that falls back to a turn) would hold it on its
        // stack; debug builds overflowed a 2 MB test thread with it.
        let result =
            Box::pin(self.run_prompt_joined(session, blocks, client, steer, opts, &joined)).await;
        // `finish_turn` put them back already when the turn itself failed, and a turn that never
        // reached its agent put them back unheld (`fail_unstarted_turn`); this is any other way.
        if result.is_err() {
            self.requeue_joined(session, &joined, true);
        }
        joined.answer.send_replace(Some(result.clone()));
        result
    }

    async fn finish_cloud_execution(
        cloud_exec: &mut Option<(
            crate::cloud_rewind::CloudTurnClient,
            crate::cloud_rewind::TurnScope,
        )>,
        session: &Session,
        turn_id: &str,
    ) {
        if let Some((cloud, scope)) = cloud_exec.take() {
            let session_id = session.id.clone();
            let turn_id = turn_id.to_owned();
            tokio::spawn(async move {
                let mut delay = Duration::from_millis(100);
                let mut attempts = 0u64;
                loop {
                    match cloud.finish_execution(&scope).await {
                        Ok(_) => break,
                        Err(error) => {
                            attempts += 1;
                            if attempts == 1 || attempts.is_power_of_two() {
                                tracing::warn!(session = %session_id, turn = %turn_id, attempts, "cloud turn finish pending: {error}");
                            }
                            tokio::time::sleep(delay).await;
                            delay = (delay * 2).min(Duration::from_secs(30));
                        }
                    }
                }
            });
        }
    }

    /// A prompt's setup up to its acceptance, bounded (`prompt_admission.rs`): it waits for admission
    /// and holds it a bounded time, and a prompt someone waits on that has no answer by its due
    /// time goes into the queue durably, accepted as queued, its setup dropped. A prompt the
    /// queue holds already takes no admission.
    async fn run_prompt_joined(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: Vec<Value>,
        client: &str,
        steer: bool,
        mut opts: PromptOptions,
        joined: &super::digest::DigestTurn,
    ) -> Result<Value, RpcError> {
        if Self::queue_holds(session, opts.prompt_id.as_deref()) {
            let admission = super::prompt_admission::Admission::none(session);
            return self
                .run_prompt_admitted(session, blocks, client, steer, opts, joined, &admission)
                .await;
        }
        use super::prompt_admission::{Admission, Stage, Unanswered};
        let unanswered = Unanswered::of(&blocks, client, &mut opts);
        let admission = opts.admission.take().unwrap_or_else(|| Admission::new(session));
        let mut setup = Box::pin(async {
            admission.acquire(session, &self.scope).await;
            self.run_prompt_admitted(session, blocks, client, steer, opts, joined, &admission).await
        });
        let Some(unanswered) = unanswered else {
            return setup.await;
        };
        if matches!(unanswered, Unanswered::Defer(_) | Unanswered::Guarded(_)) {
            admission.listen();
        }
        tokio::select! {
            biased;
            answer = &mut setup => return answer,
            () = tokio::time::sleep_until(admission.answer_due()) => {}
        }
        // Past a step it must finish, it finishes: its answer is on its way.
        if admission.committed() {
            return setup.await;
        }
        let stage = admission.stage_now();
        // Cancel a pending wait before charging the queue. If setup owns the turn,
        // keep its lock until the durable row is in place ahead of later arrivals.
        let claimed_setup = matches!(stage, Stage::DirectDispatch).then(move || setup);
        admission.release();
        let outcome = match unanswered {
            Unanswered::Defer(deferral) => {
                self.queue_unanswered(session, deferral, stage, || drop(claimed_setup))?
            }
            Unanswered::Guarded(guard) => {
                guard()?;
                return Err(super::auto_resume::retry_turn::busy());
            }
            Unanswered::Busy => return Err(super::auto_resume::retry_turn::busy()),
            Unanswered::SteerUnavailable => return Err(super::turn_cap::steer_unavailable(false)),
        };
        let mut answer = outcome.subscribe();
        self.start_restored(session);
        let dropped = || RpcError::internal("the queued run of this prompt was dropped");
        let settled = answer.wait_for(Option::is_some).await.map_err(|_| dropped())?.clone();
        settled.unwrap_or_else(|| Err(dropped()))
    }

}

/// Clears `Session::ending` once `finish_turn` leaves, however it leaves, and wakes a shutdown
/// waiting for ends under way (`shutdown.rs` `settle_ends`).
struct EndUnderWay<'a> {
    hub: &'a Hub,
    session: &'a Session,
    turn_id: &'a str,
}

impl EndUnderWay<'_> {
    fn clear(&self) {
        let mut ending = self.session.ending.lock().unwrap_or_else(|e| e.into_inner());
        if ending.as_ref().is_some_and(|t| t.turn_id == self.turn_id) {
            *ending = None;
        }
        drop(ending);
        self.hub.ends_moved.notify_waiters();
    }
}

impl Drop for EndUnderWay<'_> {
    fn drop(&mut self) {
        self.clear();
    }
}

/// Clears `slot` when it names `turn_id`; whether it did.
fn take_if_turn(slot: &StdMutex<Option<String>>, turn_id: &str) -> bool {
    let mut slot = slot.lock().unwrap_or_else(|e| e.into_inner());
    if slot.as_deref() == Some(turn_id) {
        *slot = None;
        true
    } else {
        false
    }
}

/// The `lastTurn` a turn's `turn_result` message leaves on the session, ended at `ended_at`.
pub(super) fn last_turn_of(turn_result: &Value, ended_at: u64) -> Value {
    let mut last = serde_json::Map::new();
    for k in super::views::LAST_TURN_KEYS {
        if let Some(v) = turn_result.get(k) {
            last.insert(k.to_owned(), v.clone());
        }
    }
    last.insert("endedAt".into(), json!(ended_at));
    for key in ["turnCount", "turnSeq"] {
        if let Some(value) = turn_result.get(key) {
            last.insert(key.into(), value.clone());
        }
    }
    Value::Object(last)
}

/// The chat's transcript as a rehydrated agent's first prompt gets it, under the note its session
/// holds (`Session::rehydrate_note`, a fork onto another harness), else the restore's own.
fn restored_transcript(session: &Session, transcript: &str) -> Value {
    let note = session
        .rehydrate_note
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .take()
        .unwrap_or_else(|| {
            "acpmux restored this conversation on a new agent session; tool state was not restored"
                .to_owned()
        })
        .replace('"', "'");
    json!({"type": "text", "text": format!("<restored_transcript note=\"{note}\">\n{transcript}\n</restored_transcript>\n")})
}

#[cfg(test)]
#[path = "close_why_tests.rs"]
mod close_why_tests;

#[cfg(test)]
#[path = "exit_notify_tests.rs"]
mod exit_notify_tests;

#[cfg(test)]
#[path = "first_acceptance_tests.rs"]
mod first_acceptance_tests;

#[cfg(test)]
#[path = "set_mode_unchanged_tests.rs"]
mod set_mode_unchanged_tests;
