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

mod agent_blocks;
mod close;
mod controls;
mod finish;
mod prompt_entry;

pub(super) use agent_blocks::agent_blocks;

/// Stop came during model-sized copies or agent start.
pub(super) fn stopped_before_prompt() -> RpcError {
    RpcError::new(-32000, "the turn was stopped before this prompt reached the agent")
        .with_data(json!({"reason": "stopped"}))
}

/// Its turn is cancelled by the Stop, not failed.
fn is_stopped_before_prompt(e: &RpcError) -> bool {
    e.data.as_ref().is_some_and(|d| d.get("reason").and_then(Value::as_str) == Some("stopped"))
}

/// A pre-prompt Stop's `turn_result`.
fn stopped_answer() -> Value {
    json!({"stopReason": "cancelled"})
}

/// Holds one folder per chat and a `.gitignore`.
fn pdf_attachments_root(cwd: &Path) -> PathBuf {
    cwd.join(".cmux").join("attachments")
}

/// Chat `id`'s PDF folder; none unless `id` is one plain component.
fn pdf_attachments_dir(root: &Path, id: &str) -> Option<PathBuf> {
    let plain =
        !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    plain.then(|| root.join(id))
}

/// Deletes a deleted chat's PDFs (`acp_prompt_blocks`); never follows symlinks.
/// Blocking: run off the runtime.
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

/// ACP v1 has no `document` block: Claude gets a native one; strict adapters (Codex)
/// get a workspace file, resource link and note.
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
        // Per chat, for `remove_pdf_attachments`.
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

/// The turn of `prompt_id`'s pending run and if queued. None before
/// acceptance (agent starting, checks, a Cloud claim may refuse) or between dequeue and turn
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

/// Accepts kept for resends.
pub(super) const KEPT_ACCEPTS: usize = 512;

fn outcome_token(outcome: &PromptOutcome) -> usize {
    Arc::as_ptr(outcome) as usize
}

/// Existing outcome or a new attempt, retiring the id's older receipt: the bounded ledger
/// can forget what the acceptance cache keeps, faking a duplicate.
fn begin_outcome(
    session: &Session,
    prompt_id: &str,
) -> Result<PromptOutcome, (usize, tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>)> {
    let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
    match ledger.iter().find(|(id, _)| id == prompt_id) {
        Some((_, outcome)) => Err((outcome_token(outcome), outcome.subscribe())),
        None => {
            // Pending outcomes never prune; only done ones retire.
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

/// Keeps a first run's acceptance for resends.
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

/// Drops the receipt once settled; the token check spares a newer attempt.
pub(super) fn release_acceptance(session: &Session, prompt_id: &str, outcome: &PromptOutcome) {
    let token = outcome_token(outcome);
    let mut pending = session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner());
    if pending.get(prompt_id).is_some_and(|(kept, _)| *kept == token) {
        pending.remove(prompt_id);
    }
}

/// A resend's acceptance: the first run's kept one, or its queue slot or turn (restored by an
/// earlier daemon). Waits until accepted or ended; None if it ended unaccepted.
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

/// Percent-encoded so spaces and non-ASCII paths link (Windows: drive form).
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
        // Joined messages (`digest.rs`) share its answer.
        let joined = super::digest::DigestTurn::default();
        // Boxed: a turn's large future, awaited in place (tests, `steer_queued`), overflowed a
        // 2 MB debug test thread.
        let result =
            Box::pin(self.run_prompt_joined(session, blocks, client, steer, opts, &joined)).await;
        // Requeue unless `finish_turn` or `fail_unstarted_turn` already did.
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

    /// Bounded setup to acceptance (`prompt_admission.rs`): an awaited prompt overdue is
    /// queued durably, accepted as queued. Queued prompts skip admission.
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
        // Cancel waits first; setup holds its lock till the row is durable.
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

    #[allow(clippy::too_many_arguments)]
    async fn run_prompt_admitted(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: Vec<Value>,
        client: &str,
        steer: bool,
        mut opts: PromptOptions,
        joined: &super::digest::DigestTurn,
        admission: &super::prompt_admission::Admission,
    ) -> Result<Value, RpcError> {
        // Admission orders setup (`prompt_admission.rs`): an upload can block, and a later prompt
        // must not overtake. Released at acceptance, by `queue_slot` at latest (held through a queued
        // turn, nothing could queue), or at lease lapse.
        let admitted = || admission.release();
        #[cfg(test)]
        {
            let seam = self.prompt_admission_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        // A Stop can land in setup before `session.turn` exists: keep this epoch.
        let mut cancels = session.cancels.load(Ordering::SeqCst);
        let prompt_id = opts.prompt_id.take().unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
        // Held/queued messages may name uploads.
        let mut blocks = blocks;
        let web = opts.control == Control::Web;
        // Read first: a Stop racing setup still blocks the prompt.
        let stops = session.stops.load(Ordering::SeqCst);
        admission.enter("uploads");
        crate::prompt_uploads::resolve_off_runtime(&session.id, web, &mut blocks).await?;
        if let Some(guard) = opts.race_guard.as_ref() {
            guard()?;
        }
        // A later Stop ends `ensure_child`.
        let control = opts.control;
        let trust_gate = opts.trust_gate;
        let no_queue = opts.no_queue;
        let cloud_turn = opts.cloud_turn.clone();
        if let Some(envelope) = cloud_turn.as_ref() {
            if envelope.purpose != "execute"
                || envelope.session != session.id
                || envelope.turn != prompt_id
            {
                return Err(RpcError::invalid_params("cloud execution does not match this prompt"));
            }
            session
                .validate_prepared(
                    &prompt_id,
                    &envelope.turn,
                    envelope.generation,
                    &envelope.attempt_id,
                    None,
                )
                .map_err(|e| RpcError::invalid_params(e.to_string()))?;
        }
        // `session_hold.rs` inboxes others' messages; else surge.
        let held = match self.hold_for_session_hold(session, &prompt_id, client, &blocks, &opts)? {
            Some(receipt) => Some(receipt),
            None => self.hold_surge_message(session, &prompt_id, client, &blocks, &opts)?,
        };
        if let Some(receipt) = held {
            if let Some(accept) = opts.on_accepted.take() {
                accept(receipt.clone());
            }
            return Ok(json!({"stopReason":"end_turn","_meta":{"acpmux":receipt}}));
        }
        let mut on_accepted = self.with_host_pressure(opts.on_accepted);
        // Replaced prompts (`supersede.rs`): set on commit, never on refusal.
        let supersede = opts.supersede.clone();
        let replaced = std::sync::OnceLock::<Vec<String>>::new();
        // An agent message queued as the turn hits its cap still gets its notice (`turn_cap.rs`).
        // Unclassified notices are Fyi for caps and routing.
        let notice_class = super::inbox::is_notice(opts.provenance.as_ref())
            .then_some(crate::prompt_class::PromptClass::Fyi);
        let effective_class = opts.class.or(notice_class);
        let fyi = effective_class == Some(crate::prompt_class::PromptClass::Fyi);
        let from_agent =
            super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref()).is_some()
                && !opts.send_now;
        let race_guard = opts.race_guard.clone();
        // Handle for the sender's "Sent to" (`session_handle.rs`).
        let given =
            session.read_meta(|m| m.handle.clone()).filter(|h| crate::session_handle::valid(h));
        let mut accept = |mut v: Value| {
            admission.commit();
            admitted();
            if let Some(race_guard) = race_guard.as_ref()
                && let Err(error) = race_guard()
            {
                v = json!({"raceCancelled": true, "error": error.message});
            }
            if let (Some(given), Some(obj)) = (given.as_ref(), v.as_object_mut())
                && obj.contains_key("sessionId")
            {
                obj.entry("displayName").or_insert_with(|| json!(given));
            }
            if let Some(f) = on_accepted.take() {
                if supersede.is_some() {
                    super::queue::supersede::mark(&mut v, replaced.get());
                }
                let queued = v.get("queued") == Some(&Value::Bool(true));
                f(v);
                if queued && from_agent && !fyi {
                    self.turn_cap_recheck(session);
                }
            }
        };
        // Agent messages go to the inbox, not a turn (`inbox.rs`), even mid-startup.
        let route = self.inbox_route(
            session,
            &prompt_id,
            &blocks,
            control,
            opts.send_now,
            effective_class,
            opts.provenance.as_ref(),
            opts.agent.as_deref(),
            opts.inbox,
        );
        // Held until this prompt ends: its turn or refusal (`inbox.rs`).
        let first_work = match route {
            Route::First(first) => Some(first),
            Route::Plain => None,
            Route::Inbox(agent, class, given) => {
                admission.enter("inbox");
                // Commits after the inbox journal write.
                return Box::pin(self.inbox_accept(
                    session,
                    &blocks,
                    client,
                    &prompt_id,
                    &agent,
                    class,
                    given,
                    opts.thread.as_deref(),
                    opts.provenance.as_ref(),
                    opts.human_authenticated,
                    opts.wake_or_fail,
                    opts.reply_reader.clone(),
                    &mut accept,
                ))
                .await;
            }
        };
        // Marked first work, kept across restart (`queue.rs`): sender = delegator.
        if first_work.is_some()
            && let Some(p) = opts.provenance.as_mut().and_then(Value::as_object_mut)
        {
            p.insert(super::inbox::FIRST_WORK.to_owned(), Value::Bool(true));
        }
        #[cfg(test)]
        if first_work.is_some() {
            let seam = self.first_work_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                // Drop admission or it blocks all prompts; `inbox.rs` hold suffices (`first_work_tests.rs`).
                admitted();
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        admission.enter("agent");
        let text = prompt_text(&blocks);
        let running = session.turn();
        // Agent msg past cap waits (`turn_cap.rs`).
        let capped = running.is_some()
            && !opts.send_now
            && self.turn_cap_holds(session, opts.provenance.as_ref(), opts.agent.as_deref(), fyi);
        // Notices steer only under cap, no prompt waiting (`inbox.rs`).
        let notice_held = steer
            && running.is_some()
            && super::inbox::is_notice(opts.provenance.as_ref())
            && super::inbox::notice_held(session);
        // No agent steers a review box (`inbox.rs`); the person's steer and Send now do.
        // Read with no turn too: no agent interrupt stops it.
        let review_held = from_agent && super::inbox::review_box(session);
        // No agent steer while a person's prompt waits (`inbox.rs`) (Leo, 2026-10-29: "but even
        // if im just queueing, your turn should still be ending"). It queues; `interrupt` stops
        // nothing. Person's steer and Send now go in; a digest doesn't (`inbox_digest.rs`).
        // Rechecked in `steer_end.rs`.
        let prompt_held =
            from_agent && running.is_some() && super::inbox::persons_prompt_waits(session);
        // Nor before Codex answered: codex-acp would cancel (`inbox_admit.rs`
        // `codex_unanswered`). The person's steer goes in.
        let codex_held = from_agent
            && running.is_some()
            && session.read_meta(|m| super::inbox::codex_unanswered(session, m));
        // Agents wait out the person's turn, except family and `lane_reports.rs`.
        let persons_held = from_agent
            && running.as_ref().is_some_and(|t| t.persons)
            && !super::digest::inbox_digest::is_digest(opts.provenance.as_ref())
            && !super::subsession_guard::is_family_prompt(opts.provenance.as_ref())
            && !self.own_lane_report(session, opts.provenance.as_ref());
        // The person's own steer goes into any running turn, one another agent's message started
        // too (Leo, 2026-11-05: "WHY THE FUCK ARE MY MESSAGES BEING QUEUED INSTEAD OF STEERING").
        let trigger = crate::prompt_provenance::is_trigger(opts.provenance.as_ref());
        let trigger_held = trigger || running.as_ref().is_some_and(|t| t.trigger);
        if steer
            && opts.steer_only
            && opts.interrupt_turn.as_deref().is_some_and(|expected| {
                running.as_ref().is_none_or(|turn| turn.turn_id != expected)
            })
        {
            return Err(super::turn_cap::steer_unavailable(capped));
        }
        let steer_now = steer
            && !trigger_held
            && session.steering.load(Ordering::SeqCst)
            && running.is_some()
            && !capped
            && !notice_held
            && !review_held
            && !prompt_held
            && !codex_held
            && !persons_held;
        if steer && opts.steer_only && !steer_now {
            if review_held && running.is_some() {
                return Err(super::inbox::review_box_steer_refused());
            }
            if prompt_held && !capped {
                return Err(super::inbox::prompt_waits_steer_refused());
            }
            if persons_held && !capped {
                return Err(super::inbox::persons_turn_steer_refused());
            }
            return Err(super::turn_cap::steer_unavailable(capped));
        }
        if steer_now && session.moving().is_some() {
            return Err(super::queue::moving_error(session));
        }
        // Who sent it, as the queue knows its prompts' senders (`digest.rs`).
        let agent = super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref());
        // What it asks of this chat: another agent's only, `result` when it named none.
        let class = crate::prompt_class::of_message(effective_class, agent.is_some());
        // An unread-reply question from a non-starter the inbox didn't take: replied at its
        // turn's end (`question_replies.rs`). Due here until steered (`steer_end.rs`) or its
        // turn starts; else dropped.
        let _reply_due = {
            let provenance = opts.provenance.as_ref();
            let subagent = provenance
                .and_then(|p| p.get(crate::prompt_provenance::FROM_SUBAGENT))
                .filter(|s| s.is_object())
                .cloned();
            let reads = opts.reply_reader.is_some() || opts.wake_or_fail;
            let asker = super::question_replies::asker_of(provenance);
            self.question_reply_pending(session, &prompt_id, asker, subagent, class, reads)
        };
        if steer_now {
            if cloud_turn.is_some() {
                return Err(RpcError::invalid_params(
                    "a captured cloud turn cannot steer another turn",
                ));
            }
            let turn_id = running.map(|t| t.turn_id).unwrap_or_default();
            let steer_id = prompt_id.clone();
            // May wait on child/family gate; acceptance commits admission.
            admission.enter("steer");
            let opts = PromptOptions { prompt_id: Some(prompt_id), on_accepted: None, ..opts };
            // Boxed: keeps every caller's stack small (debug test threads).
            let steered =
                Box::pin(self.steer_turn(session, blocks, client, &turn_id, opts, &mut accept))
                    .await;
            // A steer refused or taken back unread answers no question in that turn.
            if steered.is_err() {
                self.question_replies_settled(session, &steer_id, false);
            }
            return steered;
        }
        // Continuation only if chat ends on cut.
        let after_turn = opts.after_turn.clone();
        let fired = opts.fired;
        super::auto_resume::check_cut(
            session,
            after_turn.as_deref(),
            false,
            opts.provenance.as_ref(),
        )?;
        // Quiet gap: optional update; required ones go under the turn claim.
        if fired.is_none()
            && running.is_none()
            && session.respawn_when_quiet.load(Ordering::SeqCst)
            && !session.respawn_required.load(Ordering::SeqCst)
        {
            // Detached: once hibernation commits, `hibernate_held`'s kill can outlive the 3 s
            // admission bound; dropping it after `slot.take()` leaves `detaching` set, old host
            // alive. A queued prompt blocks new hibernation.
            // task-owner: one quiet restart teardown per session; admission bounds only the join.
            let quiet_restart = {
                let hub = Arc::clone(self);
                let session = Arc::clone(session);
                self.scope.spawn_named("quiet-restart-teardown", async move {
                    hub.end_quiet_stale(&session, "prompt-restart", None).await
                })
            };
            // Restored prompts have no acceptance deadline: bound their join.
            let result = if admission.queue_due().is_some() {
                Some(quiet_restart.await)
            } else {
                tokio::time::timeout(super::prompt_admission::ADMISSION_BOUND, quiet_restart)
                    .await
                    .ok()
            };
            match result {
                Some(Ok(_)) => {}
                Some(Err(error)) => {
                    tracing::warn!(
                        session = %session.id,
                        ?error,
                        "prompt quiet-restart census task failed"
                    );
                }
                None => {
                    tracing::warn!(
                        session = %session.id,
                        "prompt quiet-restart census lapsed during admission"
                    );
                }
            }
        }
        // Re-read after the quiet restart: it may have hibernated the child or ended the turn.
        let running = session.turn();
        // Probe without the child mutex. A timed-out probe isn't live (that would publish
        // "started" early). Restored/daemon prompts get their own bound.
        let probe = async {
            let child = session.child.lock().await.clone();
            match child {
                Some(child) => child.is_alive().await,
                None => false,
            }
        };
        let live = if admission.queue_due().is_some() {
            probe.await
        } else {
            tokio::time::timeout(super::prompt_admission::ADMISSION_BOUND, probe)
                .await
                .unwrap_or(true)
        };
        if !live {
            admission.enter("cold_check");
            self.cold_prompt_check(session).await?;
        }
        // Those awaits let a person's prompt take the turn lock: recheck the cut before queueing.
        if after_turn.is_some() {
            super::auto_resume::check_cut(
                session,
                after_turn.as_deref(),
                false,
                opts.provenance.as_ref(),
            )?;
        }
        // A person's steer while another prompt still starts queues, then steers in once that
        // turn shows (`queue.rs` `queue_turn`) (Leo, 2026-11-14: "but all my things should be
        // steer by default in the app?").
        let steer_on_start = steer
            && running.is_none()
            && !from_agent
            && !trigger
            && session.steering.load(Ordering::SeqCst)
            && after_turn.is_none()
            && !opts.no_queue;
        // Queued for its turn (`queue.rs`).
        let slot = super::queue::Slot {
            text: &text,
            blocks: &blocks,
            display_parts: opts.display_parts.as_ref(),
            client,
            prompt_id: &prompt_id,
            control,
            cloud_mobile: opts.cloud_mobile,
            trust_gate,
            // Held ones interrupt nothing (`turn_cap.rs`, `inbox.rs`).
            interrupt: opts.interrupt && !capped && !review_held && !prompt_held && !persons_held,
            interrupt_turn: opts.interrupt_turn.as_deref(),
            provenance: opts.provenance.as_ref(),
            agent: agent.as_deref(),
            class,
            supersede: supersede.as_deref(),
            full_access_device: opts.full_access_device.as_deref(),
            replaced: &replaced,
            no_queue: opts.no_queue,
            admitted: opts.admitted,
            after_turn: after_turn.is_some(),
            steer_on_start,
            answer_due: admission.queue_due(),
        };
        // Restored prompts (`queue.rs` `start_restored`) keep their place: not re-accepted.
        if session
            .restored
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|(id, _)| *id == prompt_id)
        {
            admitted();
        }
        admission.enter("queue");
        let (turn_id, waiting, mut guard, run) =
            match self.queue_slot(session, slot, &mut accept).await {
                Ok(slot) => slot,
                Err(done) => return done,
            };
        if !waiting {
            admission.claimed_direct_turn();
        }
        admitted();
        // Queued: cancel epoch from turn claim; direct: entry epoch.
        if waiting {
            cancels = session.cancels.load(Ordering::SeqCst);
        }
        #[cfg(test)]
        {
            let seam = self.prompt_start_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        // Debug seam: exit after `dequeued`, before turn (`durable_agents.rs`).
        #[cfg(debug_assertions)]
        if waiting && std::env::var_os("ACPMUX_TEST_EXIT_AFTER_DEQUEUE").is_some() {
            // crash-allow: debug-build test seam; the test asks for this stop, like a crash
            std::process::exit(0);
        }
        // A person's prompt first supersedes it.
        if let Err(e) = super::auto_resume::check_cut(
            session,
            after_turn.as_deref(),
            waiting,
            run.provenance.as_ref(),
        )
        // Entry provenance: edited or restored.
        .and_then(|()| super::goal_tools::check_goal_mark(session, run.provenance.as_ref()))
        {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        // Fallback may land while queued: check post-claim, restored too.
        if session.respawn_required.load(Ordering::SeqCst) {
            let restart = async {
                self.wait_required_prompt_restart(
                    session,
                    cancels,
                    no_queue || after_turn.is_some(),
                )
                .await?;
                self.cold_prompt_check(session).await
            };
            if let Err(e) = Box::pin(restart).await {
                self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
                return Err(e);
            }
        }
        // Entry now (`queue_edit.rs` edits).
        let (mut blocks, control, trust_gate, cloud_mobile) =
            (run.blocks.clone(), run.control, run.trust_gate, run.cloud_mobile);
        // Rules for `auto_resume/disk_wait.rs`.
        let refused_prompt_text = super::session::prompt_text(&run.blocks);
        let rules = RefusedRules {
            control,
            trust_gate,
            from: run
                .provenance
                .as_ref()
                .filter(|p| super::subsession_guard::is_family(Some(p)))
                .and_then(|p| p["from"].as_str()),
            slash: super::auto_resume::resent_command(&refused_prompt_text),
            goes_on: !crate::prompt_provenance::is_trigger(run.provenance.as_ref())
                && !super::idle::cache_compact::is_own(run.provenance.as_ref())
                && !super::cold_wake::is_own(run.provenance.as_ref()),
        };
        // Restored: uploads (`prompt_uploads.rs`).
        let web = control == Control::Web;
        let read = crate::prompt_uploads::resolve_off_runtime(&session.id, web, &mut blocks).await;
        if let Err(e) = read {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        let install_turn = self.harness_turn(session).await;
        let device = run.full_access_device.clone();
        let mut display_parts = run.display_parts.clone();
        // A pushed forum rule whose key moved on while it waited tells the current one.
        let mut provenance = run.provenance.clone();
        let pushed = self.forum_refresh_push(&prompt_id, &mut blocks, &mut provenance);
        if let Err(e) = self
            .check_dispatch(
                session,
                control,
                cloud_mobile,
                trust_gate,
                device.as_deref(),
                &prompt_id,
                &turn_id,
                client,
                run.provenance.as_ref(),
            )
            .await
        {
            drop(guard);
            return Err(e);
        }
        // Recheck: receiver may ask less (`subsession_guard.rs`).
        let bound = self.mdm_snapshot();
        if let Err(e) = self.family_dispatch_check(session, run.provenance.as_ref(), bound).await {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        let text = prompt_text(&blocks);
        // Retry waits (`subagent_retry.rs`); a person's never.
        if !no_queue {
            self.hold_retry_start(session, &prompt_id).await;
        }
        if (session.read_meta(super::credentials::claude_login_needs_restart)
            || (session.route_switch.load(Ordering::SeqCst) && self.route_child_is_idle(session)))
            && let Err(e) = Box::pin(self.restart_on_route(session)).await
        {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        if let Err(e) = Box::pin(self.refresh_disconnected_subscription_before_turn(session)).await
        {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        self.refresh_local_chatgpt_between_turns(session).await;
        self.refresh_local_kimi_between_turns(session).await;
        if session.cancels.load(Ordering::SeqCst) != cancels {
            // Stop overtook it: `auto_resume.stopped`, answered `retry.stopped`.
            let e = if after_turn.is_some() {
                super::auto_resume::stopped()
            } else {
                stopped_before_prompt()
            };
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        // Overtaken ones refused (`auto_resume.rs`); `prompt_line.rs` shows senders.
        let trigger = crate::prompt_provenance::is_trigger(run.provenance.as_ref());
        let persons = super::inbox::persons_prompt(run.agent.as_deref(), run.provenance.as_ref())
            && self.config.read().await.agent_inbox();
        // Masked once, reused by `turn_started` (`shown`): one secret scan, not 3.
        let shown_src = super::prompt_line::prompt_line(&text, client, provenance.as_ref());
        let mut turn =
            TurnInfo::prompted_as(client, &text, &turn_id, &prompt_id, control, &shown_src)
                .noticed(super::prompt_line::is_notice(provenance.as_ref()))
                .by_person(persons);
        let mut shown = (shown_src, turn.masked_preview.clone());
        turn.trigger = trigger;
        // Set with the turn: no read misses it.
        turn.device = run.full_access_device.clone().filter(|_| control == Control::Web);
        // Queued ones were accepted when queued.
        turn.accepted = waiting;
        // Now a Stop fences it (`cancel.rs`).
        *session.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((turn_id.to_string(), false));
        let retry = super::subagent_retry::is_retry(run.provenance.as_ref());
        let mut cloud_exec = if let Some(envelope) = cloud_turn.as_ref() {
            if envelope.session != session.id
                || envelope.turn != turn_id
                || envelope.purpose != "execute"
                || std::env::var("CMUX_PLATFORM_WORKSPACE_ID").ok().as_deref()
                    != Some(envelope.workspace.as_str())
                || std::env::var("CMUX_PLATFORM_MACHINE_ID").ok().as_deref()
                    != Some(envelope.machine.as_str())
                || session
                    .validate_prepared(
                        &prompt_id,
                        &turn_id,
                        envelope.generation,
                        &envelope.attempt_id,
                        None,
                    )
                    .is_err()
            {
                let e =
                    RpcError::invalid_params("cloud turn capability does not match this prompt");
                self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
                drop(guard);
                return Err(e);
            }
            let origin = cmux_cloud_client::backend::platform_origin_env()
                .ok_or_else(|| RpcError::invalid_params("Cloud platform is not configured"))?;
            let scope = envelope.scope();
            let auth = Arc::new(
                crate::cloud_rewind::EphemeralCapability::new(envelope.capability.clone())
                    .map_err(|e| RpcError::internal(e.to_string()))?,
            );
            let cloud = crate::cloud_rewind::CloudTurnClient::new(
                &origin,
                &scope.workspace,
                &scope.machine,
                auth,
            )
            .map_err(|e| RpcError::internal(e.to_string()))?;
            Some((cloud, scope))
        } else {
            None
        };
        // A cancelled race refuses the prompt, not just its ack.
        if let Some(race_guard) = race_guard.as_ref()
            && let Err(e) = race_guard()
        {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        // Journal + acceptance commit; until now a stall could unclaim.
        admission.commit();
        if let Err(e) =
            self.start_turn(session, after_turn.as_deref(), fired, no_queue, retry, turn)
        {
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        self.arm_turn_cap(session, &turn_id);
        // Notice lands once the prompt is written (`inbox.rs`).
        self.inbox_turn_started(session);
        // Refuse a lane report to a closing parent (`lane_reports.rs`): checked after the turn
        // is set, as `kill` marks the close first. None after shutdown began (`shutdown.rs`).
        let refused = if super::queue::refuses_closing_run(session, run.provenance.as_ref()) {
            Some(super::queue::closing_error())
        } else if super::queue::is_lane_report(run.provenance.as_ref()) && self.shutting_down() {
            Some(super::shutdown::shutting_down_error())
        } else {
            None
        };
        if let Some(e) = refused {
            *session.turn.lock().unwrap_or_else(|e| e.into_inner()) = None;
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            drop(guard);
            return Err(e);
        }
        #[cfg(test)]
        {
            let seam = self.turn_shown_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        // Claim after every refusing fence; one-use, finished on every exit.
        if let Some((cloud, scope)) = cloud_exec.as_ref()
            && let Err(error) = cloud.claim_execution(scope).await
        {
            let e = RpcError::new(-32000, format!("cloud turn claim refused: {error}"));
            self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
            Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
            drop(guard);
            return Err(e);
        }
        // Takes waiting agent messages once started (`digest.rs`); a forum push never leads.
        let parts = self.take_joined(session, &run, &prompt_id, &turn_id, joined);
        // Requeued if refused unread (`digest.rs` `requeue_unread`).
        joined.lead(&prompt_id, client, &run);
        // Answers questions (`question_replies.rs`).
        for id in std::iter::once(&prompt_id).chain(parts.iter().map(|part| &part.prompt_id)) {
            self.question_reply_in_turn(session, id, &turn_id);
        }
        let team_prompt_ids: Vec<_> = std::iter::once(prompt_id.clone())
            .chain(parts.iter().map(|part| part.prompt_id.clone()))
            .collect();
        let digested = !parts.is_empty();
        let (blocks, text) = if !digested {
            (blocks, text)
        } else {
            let sender = run.agent.clone().unwrap_or_default();
            let head =
                super::digest::Part { prompt_id: prompt_id.clone(), sender, run: run.clone() };
            let parts: Vec<_> = std::iter::once(head).chain(parts).collect();
            // Stay the person's (`person_hold.rs`).
            let blocks = if run.agent.is_none() {
                super::person_hold::person_blocks(&parts)
            } else {
                provenance = Some(super::digest::digest_provenance(&parts));
                super::digest::digest_blocks(&parts)
            };
            let text = prompt_text(&blocks);
            display_parts = None;
            (blocks, text)
        };
        let mut blocks = blocks;
        // No envelope (`prompt_line.rs`).
        let line = super::prompt_line::prompt_line(&text, client, provenance.as_ref());
        // A digest turn shows all its messages.
        if digested
            && let Some(t) = session.turn.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
            && t.turn_id == turn_id
        {
            t.show(&line);
            shown = (line.clone(), t.masked_preview.clone());
        }
        let mut draft_sent = false;
        {
            let mut m = session.meta.lock().unwrap();
            if !trigger {
                m.last_prompt = Some(short_text(&line, 200));
                draft_sent = drafts::clear_sent_draft(&mut m, &text);
                // Titled by the sender's words, never the envelope they came in.
                let words = super::prompt_line::prompt_words(&text, client, provenance.as_ref());
                super::titles::set_fallback_title(&mut m, &words);
                m.preview = Some(String::new());
            }
            // A first turn's sender is its delegator (`inbox.rs`), named at turn start: none if refused
            // first. Its own sender, not a digest's (`digest.rs`); kept if a person's prompt went first.
            if (m.turn_count == 0 || super::inbox::is_first_work(run.provenance.as_ref()))
                && let Some(from) = super::inbox::sender_session(run.provenance.as_ref())
                && from != m.id
            {
                m.delegator = Some(from);
            }
            // Creation snapshot, applied once here; later settings never change it. System-channel
            // rules come via `context_inventory::launch_args`. Appended: display parts index blocks.
            if !m.cmux_context_delivered && control != Control::Web {
                crate::context_inventory::append_snapshot(m.cmux_context.as_deref(), &mut blocks);
            }
            m.turn_count += 1;
        }
        // The sent draft is gone on every replica of the person's (`hub/synced.rs`).
        if draft_sent {
            self.synced_record(super::synced::draft_key(&session.id), Value::Null);
        }
        // Rate-reset note (`rate_hold.rs`), appended; never to a slash command.
        if !text.trim_start().starts_with('/')
            && let Some(note) = Self::take_rate_note(session)
        {
            blocks.push(json!({"type": "text", "text": note}));
        }
        // A turn on lane reports only reports nothing (`lane_reports.rs`).
        self.lane_turn_started(session, provenance.as_ref());
        // Family prompts (`subsessions.rs`) never clear a Web floor.
        let family = super::subsession_guard::is_family_prompt(run.provenance.as_ref());
        if control == Control::Web || !family {
            session.floor.mark_last_turn(control == Control::Web, device.clone());
        }
        session
            .floor
            .cloud_mobile_turn
            .store(control == Control::Web && run.cloud_mobile, Ordering::SeqCst);
        self.reset_stream(session);
        // A forced Stop ended the turn: stale compaction mustn't cancel this one.
        session.compacting.store(false, Ordering::SeqCst);
        // Kept so a restart re-queues an unstarted turn as it came (`unstarted_prompt.rs`).
        let msg = json!({"text": text, "client": client, "promptId": prompt_id, "turnId": turn_id, "control": control.as_str(), "cloudMobile": run.cloud_mobile, "trustGate": run.trust_gate});
        let msg = crate::prompt_provenance::marked(msg, provenance.as_ref());
        self.append_prompt(session, msg, &blocks, display_parts.as_ref());
        if trigger {
            self.start_trigger_background(session, &turn_id);
        }
        if !waiting {
            // Started at once: only prompts a failed turn holds can wait under its key.
            if let Some(key) = supersede.as_deref() {
                let _ =
                    replaced.set(self.supersede_queued(session, key, agent.as_deref(), &prompt_id));
            }
            // From here a second copy of the prompt hears this turn (`pending_turn`).
            if let Some(turn) = session.turn.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
                && turn.turn_id == turn_id
            {
                turn.accepted = true;
            }
            accept(
                json!({"sessionId": session.id, "promptId": prompt_id, "turnId": turn_id, "queued": false, "state": "started"}),
            );
        }
        // Acked before the agent restarts: prompt_accepted at once. `woke` logs the waker
        // (`idle_governor.rs`).
        let person = super::prompt_sender::person_turn(&run, provenance.as_ref());
        self.wake_cause(
            session,
            super::idle_governor::prompt_wake_cause(person, provenance.as_ref()),
        );
        // Suggestions: person-started only.
        session
            .start_for
            .store(super::host_level::start_for(&run, provenance.as_ref()), Ordering::SeqCst);
        // Boxed: inline starts overflowed debug's 2 MiB stack after #27484. A move's cut
        // continuation resumes itself (`claude_stdio/resume_cut.rs`).
        session
            .resume_cut_ask
            .store(super::auto_resume::silent(provenance.as_ref()), Ordering::SeqCst);
        session.resumed_cut.store(false, Ordering::SeqCst);
        // Cold start? For its trace (`send_trace.rs`), if tracing.
        let trace_cold =
            crate::send_trace::waiting(&session.id) && session.child.lock().await.is_none();
        let mut started = Box::pin(self.child_for_since(session, stops)).await;
        // Failover profile can't start: return (`fallback_start.rs`).
        if let Err(e) = &started
            && Box::pin(self.back_from_fallback(session, e, &turn_id)).await
        {
            started = Box::pin(self.child_for_since(session, stops)).await;
        }
        // A late start is retried, not failed.
        let started =
            Box::pin(self.retry_late_start(session, stops, cancels, &prompt_id, &turn_id, started))
                .await;
        // Only this turn's start resumes the cut turn, never a later one.
        session.resume_cut_ask.store(false, Ordering::SeqCst);
        let started = match started {
            Ok(child) => match Box::pin(self.check_local_subscription_child(session, &child)).await
            {
                Ok(()) => session
                    .meta()
                    .agent_session_id
                    .map(|sid| (child, sid))
                    .ok_or_else(|| RpcError::internal("no agent session")),
                Err(e) => Err(e),
            },
            Err(e) => Err(e),
        };
        let (mut child, agent_sid) = match started {
            Ok(started) => started,
            Err(mut e) => {
                // A turn the shutdown settles writes no end of its own (`start_retry.rs`).
                let failed = self.fail_unless_shutdown_settles(
                    session,
                    &prompt_id,
                    &turn_id,
                    &e,
                    joined,
                    Some(&rules),
                );
                if !failed && self.hands_off(session) {
                    super::digest::forget_joined(Some(joined));
                }
                // Nor with its shutdown-caused error: it hears the daemon is restarting (chaos fault
                // `daemon-restart-session-new`).
                if !failed && self.shutting_down() && e.message != super::shutdown::SHUTTING_DOWN {
                    tracing::info!(session = %session.id, "agent start ended by the shutdown: {e}");
                    e = super::shutdown::shutting_down_error();
                }
                Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
                drop(guard);
                return Err(e);
            }
        };
        // The new process resumes the cut turn itself: this prompt is carried, not written, so
        // nothing rides on it; a refusal before it kills the process.
        let resumed = session.resumed_cut.swap(false, Ordering::SeqCst);
        // A Web steer while the agent started made this a Web turn.
        let control = session.turn().map_or(control, |t| t.control);
        // Start may change mode (spawn, resume, pool): recheck.
        if let Err(e) = self
            .check_dispatch(
                session,
                control,
                cloud_mobile,
                trust_gate,
                device.as_deref(),
                &prompt_id,
                &turn_id,
                client,
                run.provenance.as_ref(),
            )
            .await
        {
            // Refused mid-shutdown (chaos fault `daemon-restart-session-new`): no end; next daemon
            // requeues (`unstarted_prompt.rs`). Decided under the shutdown lock.
            if self.fail_unless_shutdown_settles(
                session,
                &prompt_id,
                &turn_id,
                &e,
                joined,
                Some(&rules),
            ) {
                if session.status() == SessionStatus::Disconnected {
                    self.set_status(session, NotWaiting::Ready);
                }
            } else if self.hands_off(session) {
                super::digest::forget_joined(Some(joined));
            }
            if resumed {
                child.kill().await;
            }
            Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
            drop(guard);
            return Err(e);
        }
        // MDM off push waits for the write.
        let mut family_gate = match self.family_gate(session, run.provenance.as_ref()).await {
            Ok(gate) => gate,
            Err(e) => {
                self.refuse_dequeued(session, waiting, &prompt_id, &turn_id, client, &e);
                self.refuse_started_turn(session, &prompt_id, &turn_id, &e, joined, &rules);
                if resumed {
                    child.kill().await;
                }
                Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
                drop(guard);
                return Err(e);
            }
        };
        // System-channel rules the start lacked (own value, too long, guarded move): once here.
        // Read after the start records `spawn_argv`.
        let rules_owed = !resumed && control != Control::Web && {
            let m = session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            !m.cmux_rules_in_transcript
                && crate::context_inventory::append_owed_rules(
                    m.cmux_context.as_deref(),
                    m.spawn_argv.as_deref(),
                    &mut blocks,
                )
        };
        // After digest rebuild and display record; slash commands get no notices.
        let team_enabled =
            self.config.read().await.mesh_relay.as_ref().is_some_and(|relay| relay.team_messaging);
        let team_messages =
            if !resumed && team_enabled && super::forum::slash_command(&blocks).is_none() {
                self.take_team_messages(session)
            } else {
                Vec::new()
            };
        // Guests' prompts name the sender to the agent (`author::agent_label`).
        if super::forum::slash_command(&blocks).is_none()
            && let Some(label) = crate::author::agent_label(provenance.as_ref())
        {
            blocks.insert(0, label);
        }
        super::team_information::prepend(&mut blocks, &team_messages);
        // Delivered once the harness writer took it: `on_sent` logs it.
        let confirm_team_write = !team_messages.is_empty()
            || (team_enabled && self.has_team_work(session, &team_prompt_ids))
            || super::inbox::is_notice(provenance.as_ref());
        if resumed {
            // Its own transcript is what it goes on from.
        } else if session.take_rehydrate()
            && let Some(transcript) = self.transcript(session, REPLAY_CHARS, &prompt_id)
        {
            // The whole transcript covers what an older agent session lacked too.
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).agent_behind_seq = None;
            blocks.insert(0, restored_transcript(session, &transcript));
        } else if let Some(block) = self.missed_turns(session, REPLAY_CHARS) {
            // Older copy resumed (`journal_restore.rs`): newer turns.
            blocks.insert(0, block);
        }
        // The forum rules this session was not told yet (`hub/forum.rs`).
        let mut told = if resumed {
            Default::default()
        } else {
            self.forum_context(session, pushed.clone(), &mut blocks).await
        };
        // Prefetched files, last, after the cached prefix (`prefetch.rs`).
        if !resumed && control != Control::Web && super::forum::slash_command(&blocks).is_none() {
            self.prefetch_into(session, &text, &turn_id, &mut blocks).await;
        } else {
            *session.prefetch.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        // Plan-and-stop ask (`plan_first.rs`).
        if !resumed
            && person
            && session.meta.lock().unwrap_or_else(|e| e.into_inner()).turn_count == 1
            && super::forum::slash_command(&blocks).is_none()
            && let Some(block) = super::plan_first::start(&session.id, &turn_id, &text)
        {
            blocks.push(block);
        }
        // Start/end rules (`turn_rules.rs`).
        if !resumed && let Some(said) = self.turn_rules_start(session, &text) {
            blocks.push(
                json!({"type": "text", "text": said, "_meta": {"acpmux": {"context": true}}}),
            );
        }
        // What a sidecar rule found at the last turn's end, said once (`sidecars.rs`).
        if !resumed && let Some(said) = self.sidecars_start(session) {
            blocks.push(
                json!({"type": "text", "text": said, "_meta": {"acpmux": {"context": true}}}),
            );
        }
        session.stderr_tail.lock().unwrap().clear();
        // Ends a Stop hold only if begun under it.
        session.turn_hold.store(session.stop_hold.load(Ordering::SeqCst), Ordering::SeqCst);
        let turn_seq = self
            .append(
                session,
                "mux",
                "turn_started",
                json!({"prompt": short_text(&text, 200), "promptLine": if line == shown.0 { std::mem::take(&mut shown.1) } else { super::auto_resume::shown_line(&line) }, "client": client, "promptId": prompt_id, "turnId": turn_id, "control": control.as_str(), "trustGate": trust_gate, "persons": persons, "trigger": trigger, "cloudMobile": run.cloud_mobile, "device": device.as_deref().filter(|_| control == Control::Web)}),
            )
            .seq;
        // Pre-turn page shot (`turn_shots.rs`).
        super::turn_shots::turn_began(session, &turn_id);
        // The gap it ends joins the chat's rhythm (`residency.rs`).
        self.rhythm_turn_began(session);
        // Its frames as the page forms (`turn_frames.rs`), at no agent tokens.
        super::turn_frames::turn_began(session, &turn_id);
        // Built first: model copies take time a Stop may arrive in (`model_copies.rs`).
        let wire = agent_blocks(self, session, &blocks).await;
        let stopped = session.cancels.load(Ordering::SeqCst) != cancels
            || session.stops.load(Ordering::SeqCst) != stops;
        let control = {
            let mut turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(t) = turn.as_mut() {
                t.turn_seq = turn_seq;
            }
            turn.as_ref().map_or(control, |t| t.control)
        };
        let wire = match wire {
            // A remote device took the turn meanwhile: the prompt goes without copies.
            Ok(_) if control == Control::Web => acp_prompt_blocks(session, &blocks),
            wire => wire,
        };
        let wire = match wire {
            Ok(wire) if !stopped => wire,
            Ok(_) => {
                let e = stopped_before_prompt();
                self.refuse_started_turn(session, &prompt_id, &turn_id, &e, joined, &rules);
                if resumed {
                    child.kill().await;
                }
                self.forum_turn_end(session, &told, false);
                Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
                drop(guard);
                return Err(e);
            }
            Err(e) => {
                self.refuse_started_turn(session, &prompt_id, &turn_id, &e, joined, &rules);
                self.forum_turn_end(session, &told, false);
                if resumed {
                    child.kill().await;
                }
                Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
                drop(guard);
                return Err(e);
            }
        };
        // Floor fired pre-send: skip; later its cancel follows (`remote_floor.rs`). Ended
        // Full access too (`full_access_hold`).
        let full_access_ended = || {
            self.full_access_hold(&session.meta(), control, device.as_deref())
                .err()
                .map(|_| "remote.full_access_device")
        };
        if control == Control::Web
            && let Some(reason) = self.remote_floor_breach(session).or_else(full_access_ended)
        {
            let e = RpcError::new(-32000, "the remote floor cancelled this turn before its prompt")
                .with_data(json!({"reason": reason}));
            self.refuse_started_turn(session, &prompt_id, &turn_id, &e, joined, &rules);
            self.forum_turn_end(session, &told, false);
            if resumed {
                child.kill().await;
            }
            Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
            drop(guard);
            return Err(e);
        }
        // Its stalled count starts once its prompt is written (`stalled_turn.rs`).
        self.hold_stalled_count(session);
        // A new turn's own end decides the dot (`work_below.rs`).
        if !trigger {
            self.clear_deferred_unread(session);
        }
        self.end_foreground_subagents(session);
        self.set_status(session, NotWaiting::Running);
        self.watch_silent_turn(session, &turn_id).await;
        // Tests only: a pause right before the write (`full_access_bound::WriteSeam`).
        #[cfg(test)]
        self.pause_at_family_write().await;
        let fence = family_gate.take().map(|hold| self.hold_until_written(session, hold));
        // An unhanded fence is cut: nothing waits on it (review 86 of #23322).
        let _unsent = crate::agent::CutOnDrop(fence.as_ref());
        // After the first prompt is written: the session-info title can still win
        // before the cheap completion is spent.
        let delivers_context = !resumed
            && control != Control::Web
            && blocks.iter().any(|b| b.pointer("/_meta/acpmux/contextSource").is_some());
        let person = super::prompt_sender::person_turn(&run, provenance.as_ref());
        // Only a person's own turn makes a recap worth asking for (`away_recap.rs`).
        self.recap_turn_started(session, person);
        // A person waits on its tools: out of background class (`cpu_class.rs`, item 6).
        let lifted = person && child.person_turn(true).await;
        let params = if resumed {
            // Self-resumed turn: adopted, nothing written (`carry.rs`).
            json!({"sessionId": agent_sid, "prompt": [], "_meta": {"carried": true}})
        } else {
            // A fan-in turn's provenance is its digest's, not its head's.
            super::prompt_sender::run_params(&agent_sid, json!(wire), &run, provenance.as_ref())
        };
        let mut result = super::steer_end::agent_prompt_hook(
            session,
            &child,
            params,
            &turn_id,
            false,
            false,
            fence.as_ref(),
            confirm_team_write || delivers_context,
            None,
            || {
                crate::send_trace::handed(&session.id, trace_cold);
                if delivers_context {
                    let mut m =
                        session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    m.cmux_context_delivered = true;
                    if rules_owed {
                        crate::context_inventory::record_rules_in_transcript(&mut m, turn_seq);
                    }
                    drop(m);
                    self.save_meta(session);
                }
                self.mark_team_messages(session, &team_messages);
                if team_enabled {
                    self.mark_team_work(session, &team_prompt_ids);
                }
                self.watch_stalled_turn(session, None);
                // Written: new inbox items may steer in behind it (`inbox.rs`).
                self.inbox_prompt_written(session, &prompt_id);
                // A Codex chat's stop condition becomes its goal now that a turn has its task.
                self.codex_goal_after_prompt(session, &child, &agent_sid);
                self.title_after_prompt(session)
            },
        )
        .await;
        if lifted {
            child.person_turn(false).await;
        }
        // The account behind this harness is exhausted: move the session
        // onto its fallback profile (the subrouter pool for Claude), which
        // resumes the same agent session, and run the prompt once more.
        // A fallback that cannot start now takes no turn: `(profile, why)`.
        let mut unstartable = None;
        if let Err(e) = &result {
            // A pool launcher dying on the prompt (proxy down) fails over too.
            // No failover after a Stop or an MDM off (review 3 of #26034).
            // Exit and stderr come separately: drain before judging auth failover.
            Self::drain_inbound(session).await;
            let stderr =
                session.stderr_tail.lock().unwrap().iter().cloned().collect::<Vec<_>>().join("\n");
            let dead_limit = e.message.starts_with("agent process closed")
                && is_limit_error(&stderr)
                && !super::turn_errors::is_usage_limit_error(&stderr)
                && !super::turn_errors::is_gateway_error(&stderr);
            let mut target = if ((is_limit_error(&e.message)
                && !super::turn_errors::is_usage_limit_error(&e.message)
                && !super::turn_errors::is_gateway_error(&e.message))
                || dead_limit)
                && session.stops.load(Ordering::SeqCst) == stops
                && !child.ended_on_purpose()
            {
                self.fallback_profile(session).await
            } else {
                None
            };
            // Unstartable route (missing key): stay put, not on a profile every
            // later turn fails on (`fallback_start.rs`).
            if let Some(to) = &target
                && let Some(why) = Box::pin(self.route_refusal(&session.meta(), to)).await
            {
                unstartable = Some((to.clone(), why.message));
                target = None;
            }
            if let Some(to) = target {
                let from = session.read_meta(|m| m.harness.clone());
                // Before logging: a later /context from the old agent isn't the fallback's.
                if let Some(old) = session.child.lock().await.as_ref() {
                    old.retire();
                }
                self.append(
                    session,
                    "mux",
                    "failover",
                    json!({"from": from, "to": to, "reason": e.message, "turnId": turn_id}),
                );
                // New agent: old silence and tools aren't its; count starts at its prompt.
                self.hold_stalled_count(session);
                // Resumed by the own profile if the fallback can't start.
                let kept = super::fallback_start::ConversationMark::of(session);
                let turn = session.turn();
                self.detach_child(session).await;
                self.resume_before_turn();
                *session.turn.lock().unwrap_or_else(|e| e.into_inner()) = turn;
                self.set_status(session, NotWaiting::Running);
                {
                    let mut m = session.meta.lock().unwrap();
                    m.harness = to.clone();
                    // Old harness's /context and usage limits aren't the fallback's.
                    m.context_breakdown = None;
                    m.usage_limits = None;
                }
                self.save_meta(session);
                let control = session.turn().map_or(control, |t| t.control);
                let fallback = match Box::pin(self.child_for_since(session, stops)).await {
                    Ok(child) => Box::pin(self.check_local_subscription_child(session, &child))
                        .await
                        .map(|()| child),
                    Err(e) => Err(e),
                };
                let refusal = match &fallback {
                    Ok(_) => match self
                        .check_dispatch(
                            session,
                            control,
                            cloud_mobile,
                            trust_gate,
                            device.as_deref(),
                            &prompt_id,
                            &turn_id,
                            client,
                            run.provenance.as_ref(),
                        )
                        .await
                    {
                        // Rechecked and held until resent: an off push may have come (`family_gate`).
                        Ok(()) => match self.family_gate(session, run.provenance.as_ref()).await {
                            Ok(hold) => {
                                family_gate = hold;
                                None
                            }
                            Err(e) => Some(e),
                        },
                        Err(e) => Some(e),
                    },
                    Err(_) => None,
                };
                match (fallback, refusal) {
                    // A new dispatch: its refusal (trust, mode, D13) is the turn's error.
                    (Ok(_), Some(e)) => result = Err(e),
                    (Ok(child2), None) => {
                        // The turn ends on the fallback's agent: `finish_turn` reads its life.
                        child = child2.clone();
                        // Still the person's turn: stay lifted, or failover drops tool priority.
                        let lifted_fallback = person && child2.person_turn(true).await;
                        // No resume (another store): fresh, transcript first.
                        let mut blocks = blocks;
                        // Rules its start lacked, per its own command line.
                        let rules_owed_here = !rules_owed && control != Control::Web && {
                            let m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                            !m.cmux_rules_in_transcript
                                && crate::context_inventory::append_owed_rules(
                                    m.cmux_context.as_deref(),
                                    m.spawn_argv.as_deref(),
                                    &mut blocks,
                                )
                        };
                        // Owed here, or kept from a maybe-unconfirmed first write.
                        let rules_in_message = rules_owed || rules_owed_here;
                        if session.take_rehydrate()
                            && let Some(transcript) =
                                self.transcript(session, REPLAY_CHARS, &prompt_id)
                        {
                            blocks.insert(0, restored_transcript(session, &transcript));
                            // The new agent session gets every rule again.
                            told = self.forum_retell(session, pushed.clone(), &mut blocks).await;
                        }
                        // Its start read the chat ready: the turn runs on.
                        self.set_status(session, NotWaiting::Running);
                        if let Some(sid2) = session.read_meta(|m| m.agent_session_id.clone()) {
                            // A Stop since start (during copies, or while agentless: `cancel.rs`):
                            // not written. Unblockable prompt errs so `finish_turn` settles it.
                            let wire = agent_blocks(self, session, &blocks).await;
                            let stopped = session.cancels.load(Ordering::SeqCst) != cancels
                                || session.stops.load(Ordering::SeqCst) != stops;
                            let fence = family_gate
                                .take()
                                .map(|hold| self.hold_until_written(session, hold));
                            // Not handed on (a Stop meanwhile): cut, so nothing waits on it.
                            let _unsent = crate::agent::CutOnDrop(fence.as_ref());
                            // Stop and stall ends apply (`cancel.rs`, `stalled_turn.rs`).
                            result = match wire {
                                Err(e) => Err(e),
                                Ok(_) if stopped => Err(stopped_before_prompt()),
                                Ok(wire) => {
                                    super::steer_end::agent_prompt_hook(
                                        session,
                                        &child2,
                                        // Its sender and marks as on the first write.
                                        super::prompt_sender::run_params(
                                            &sid2,
                                            json!(wire),
                                            &run,
                                            provenance.as_ref(),
                                        ),
                                        &turn_id,
                                        false,
                                        false,
                                        fence.as_ref(),
                                        // Owed rules are recorded only once the writer took them.
                                        confirm_team_write || rules_in_message,
                                        None,
                                        || {
                                            if rules_in_message {
                                                crate::context_inventory::record_rules_in_transcript(
                                                    &mut session
                                                        .meta
                                                        .lock()
                                                        .unwrap_or_else(|e| e.into_inner()),
                                                    turn_seq,
                                                );
                                                self.save_meta(session);
                                            }
                                            self.mark_team_messages(session, &team_messages);
                                            if team_enabled {
                                                self.mark_team_work(session, &team_prompt_ids);
                                            }
                                            self.watch_stalled_turn(session, None);
                                            self.inbox_prompt_written(session, &prompt_id);
                                        },
                                    )
                                    .await
                                }
                            };
                        }
                        if lifted_fallback {
                            child2.person_turn(false).await;
                        }
                    }
                    // Can't start: back to the old profile and conversation, failing
                    // with its error; its leftover agent is dropped.
                    (Err(e2), _) => {
                        let turn = session.turn();
                        self.detach_child(session).await;
                        self.resume_before_turn();
                        *session.turn.lock().unwrap_or_else(|e| e.into_inner()) = turn;
                        self.set_status(session, NotWaiting::Running);
                        kept.restore(session);
                        self.move_profile(session, &from, &e2.message, &turn_id, true);
                        result = Err(super::fallback_start::fallback_not_started(
                            e,
                            &from,
                            &to,
                            &e2.message,
                        ));
                    }
                }
            }
        }
        if let Some((to, why)) = unstartable
            && let Err(e) = &result
        {
            let from = session.read_meta(|m| m.harness.clone());
            self.append(
                session,
                "mux",
                "failover_skipped",
                json!({"from": from, "to": to, "reason": e.message, "error": why, "turnId": turn_id}),
            );
            result = Err(super::fallback_start::fallback_not_started(e, &from, &to, &why));
        }
        let ids = json!({"promptId": prompt_id, "turnId": turn_id, "turnSeq": turn_seq});
        // Agent's words before `finish_turn` adds stderr; a `detach_child` end
        // is no connection error.
        let agent_error = result.as_ref().err().map(|e| e.message.clone());
        let detached = session.turn().is_none_or(|t| t.turn_id != turn_id);
        // Agent runs on with later steers: next turn starts now
        // (`carried_turn.rs`). Boxed: small future.
        let carried = self.next_carried(session, &turn_id, &result);
        let mut result = self
            .finish_turn(
                session,
                &child,
                result,
                &prompt_id,
                &turn_id,
                turn_seq,
                Some(joined),
                crate::prompt_provenance::is_trigger(run.provenance.as_ref()),
                carried.as_deref(),
            )
            .await;
        Self::finish_cloud_execution(&mut cloud_exec, session, &turn_id).await;
        if let Some(c) = &carried {
            self.start_carried(session, &child, &turn_id, c, guard.take_slot(), install_turn);
        }
        // A rule counts as told once the agent answered the prompt that carried it.
        self.forum_turn_end(session, &told, result.is_ok());
        // Cut turns resume (`auto_resume.rs`) unless carried or cache_compact's.
        let goes_on = !trigger
            && !super::idle::cache_compact::is_own(run.provenance.as_ref())
            && !super::cold_wake::is_own(run.provenance.as_ref());
        // Cut `/compact` is resent (`auto_resume::resent_command`).
        let cut_text = super::session::prompt_text(&run.blocks);
        let slash = super::auto_resume::resent_command(&cut_text);
        let cut = match (&result, detached) {
            (Err(e), false) if carried.is_none() && goes_on => Some(super::auto_resume::CutTurn {
                // A family message's continuation speaks for its sender (`is_family`).
                from: run
                    .provenance
                    .as_ref()
                    .filter(|p| super::subsession_guard::is_family(Some(p)))
                    .and_then(|p| p["from"].as_str()),
                prompt_id: &prompt_id,
                turn_id: &turn_id,
                control,
                trust_gate,
                error: super::turn_errors::continuation_error(agent_error.as_deref(), &e.message),
                not_before: super::auto_resume::reset_hint::error_reset_at(
                    e.data.as_ref(),
                    now_ms(),
                ),
                slash,
            }),
            _ => None,
        };
        self.schedule_auto_resume(session, &turn_id, cut);
        // Pool answers again (`auto_resume/capacity_gate.rs`).
        if result.is_ok() && !detached {
            self.capacity_gate_answered(session);
        }
        // Own model back after capacity fallback (`auto_resume/capacity_failover.rs`).
        if !detached
            && result
                .as_ref()
                .is_ok_and(|v| v.get("stopReason").and_then(Value::as_str) != Some("cancelled"))
        {
            self.restore_after_capacity(session);
        }
        // Restart under the lock: next queued turn finds it running (`cancel.rs`).
        self.respawn_stopped_agent(session, &turn_id, stops).await;
        // Route changed: move before the next turn (route_switch.rs); a failed
        // restart is reported by the next spawn. Not carried turns; work below
        // waits for quiet (`restart_waits_for_work_below`).
        if session.route_switch.load(Ordering::SeqCst)
            && carried.is_none()
            && !self.restart_waits_for_work_below(session)
        {
            let _ = self.restart_on_route(session).await;
        }
        drop(guard);
        if let Ok(v) = &mut result {
            merge_mux_meta(v, ids);
        }
        result
    }
}

/// Clears `Session::ending` on any `finish_turn` exit; wakes `shutdown.rs` `settle_ends`.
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

/// `turn_result`'s `lastTurn`, ended at `ended_at`.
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

/// Rehydrated first-prompt transcript under `Session::rehydrate_note`
/// (fork), else the restore's note.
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
