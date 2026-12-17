//! Retry admission and execution for automatic continuations.

use super::*;

impl Hub {
    /// Starts the chat's turn (`run_prompt`). A continuation (`after` its cut turn) that Stop
    /// or close overtook since it fired is refused instead, in one step with Stop's check. A
    /// prompt that never waits (`exclusive`, `PromptOptions::no_queue`) is refused `retry.busy`
    /// while a continuation may still answer for the chat's cut turn (under the lock its fire
    /// takes) or Claude Code runs a turn of its own: the last check before its turn is set.
    pub(crate) fn start_turn(
        &self,
        session: &Session,
        after: Option<&str>,
        fired: Option<u64>,
        exclusive: bool,
        subagent_retry: bool,
        turn: super::TurnInfo,
    ) -> Result<(), RpcError> {
        self.resume_before_turn();
        self.warm_prompt_stops(session);
        let mut pending = session.auto_resume.lock();
        // Transfer replacement seals the old instance before staging its store. Reject before
        // installing a TurnInfo so a fired retry cannot start against the incoming journal.
        if session.replaced.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(superseded());
        }
        if self
            .prompt_stop_set(session)?
            .as_ref()
            .is_some_and(|roots| roots.contains(split_attempt(&turn.prompt_id).0))
        {
            return Err(super::super::turns::stopped_before_prompt());
        }
        Self::compaction_started(session, &turn);
        let continuation = is_pending(pending.as_ref());
        if exclusive
            && (continuation || session.harness_turn.load(std::sync::atomic::Ordering::SeqCst))
        {
            return Err(retry_turn::busy());
        }
        // A fired task a Stop overtook: refused even when its mark is gone (its Stopping mark
        // past its bound) or a later fire took the chat (#54378).
        if fired.is_some_and(|fired_gen| !session.auto_resume.current(fired_gen)) {
            return Err(stopped());
        }
        if let Some(cut) = after {
            let mark = match pending.as_ref() {
                Some(Mark::Firing(t, fired_gen))
                    if t == cut && fired.is_none_or(|f| f == *fired_gen) =>
                {
                    Some(true)
                }
                Some(Mark::Stopped(t)) if t == cut => Some(false),
                // Its task clears it once it ends.
                Some(Mark::Stopping { turn: t, .. }) if t == cut => return Err(stopped()),
                _ => None,
            };
            if mark.is_some() {
                pending.take();
            }
            if mark == Some(false) {
                return Err(stopped());
            }
        }
        // A subagent retry skipped since its prompt went out, or that no attempt of this daemon
        // sent (one a restart or a move restored), does not start (`subagent_retry.rs`).
        let prompt_id = turn.prompt_id.clone();
        // The person waits on their own turn until its first token (`hub/cpu_pressure.rs`).
        let waited = turn.persons && !turn.trigger;
        self.subagent_retries.start(&session.id, &prompt_id, subagent_retry, || {
            session.awaiting_reply.store(waited, std::sync::atomic::Ordering::SeqCst);
            *session.turn.lock().unwrap_or_else(|e| e.into_inner()) = Some(turn);
            if waited {
                super::super::cpu_pressure::wake();
            }
        })
    }

    /// Sets the wait of the chat's continuation of `cut_turn`, when it still waits: what the
    /// session row's `retry` shows.
    pub(super) fn set_retry(
        &self,
        session: &Session,
        cut_turn: &str,
        wait: RetrySummary,
        msg: Value,
    ) -> bool {
        match session.auto_resume.lock().as_mut() {
            Some(Mark::Waiting { turn, retry, .. })
                if turn == cut_turn
                    && !session.replaced.load(std::sync::atomic::Ordering::SeqCst) =>
            {
                *retry = Some(wait);
                // Before Stop can clear the mark and record its terminal decision: recovery
                // must never find the schedule after the cancellation it superseded.
                self.append(session, "mux", "auto_resume_scheduled", msg);
                true
            }
            _ => false,
        }
    }

    /// The session row's `retry` and `retryDeciding`, from one read of the chat's mark, so a row
    /// never shows its failed turn settled while its retry is being set. `retry`: the wait of a
    /// continuation that may still answer for the chat's cut turn, null when none waits or the
    /// chat moved on. `retryDeciding`: `last` (the row's `lastTurn`) failed on an error a retry
    /// answers ([`super::turn_errors::resume_cause`]) and whether, and when, it is retried is not
    /// settled yet: its end is being settled, its retry's time is not set yet, or its retry is
    /// starting or runs. `_acpmux/wait` holds its answer for such a row (`server/wait.rs`).
    pub(crate) fn retry_row(
        &self,
        session: &Session,
        last: Option<&Value>,
    ) -> (Option<RetrySummary>, bool) {
        let failed = last
            .filter(|t| t.get("status").and_then(Value::as_str) == Some("failed"))
            .filter(|t| {
                retry_decided_on(t.get("errorText").and_then(Value::as_str).unwrap_or_default())
            });
        let cut = failed.and_then(|t| t.get("turnId").and_then(Value::as_str));
        let snapshot = || {
            let pending = session.auto_resume.lock();
            let mark = pending.as_ref();
            let waiting = match mark {
                Some(Mark::Waiting { turn, retry: Some(retry), .. }) => {
                    Some((turn.clone(), retry.clone()))
                }
                _ => None,
            };
            let deciding = cut.is_some_and(|cut| match mark {
                Some(Mark::Ending(t) | Mark::Firing(t, _)) => t == cut,
                Some(Mark::Waiting { turn, retry: None, .. }) => turn == cut,
                Some(_) => false,
                // Its retry's turn started since the row read `turn` (`start_turn` sets it
                // under this lock, as the mark goes).
                None => session.turn().is_some_and(|t| {
                    let root = failed.and_then(|f| f["promptId"].as_str()).map(split_attempt);
                    let (of, attempt) = split_attempt(&t.prompt_id);
                    attempt > 0 && root.is_some_and(|(root, _)| root == of)
                }),
            });
            (waiting, deciding)
        };
        settled_retry_row(snapshot, |cut_turn| still_cut(session, cut_turn))
    }

    /// Fires the chat's waiting continuation when it still answers for `cut_turn`: its mark
    /// stays, as firing, until its turn starts. Its generation, for `PromptOptions::fired` and
    /// [`Hub::clear_fired`]. Else why it does not: `superseded` when a newer turn took its mark
    /// or the chat moved on, `stopped` when Stop or close took it.
    pub(super) fn fire_pending(
        &self,
        session: &Session,
        cut_turn: &str,
    ) -> Result<u64, &'static str> {
        let mut pending = session.auto_resume.lock();
        match pending.as_ref() {
            Some(Mark::Waiting { turn, .. }) if turn == cut_turn => {
                let fired_gen = session.auto_resume.next_generation();
                pending.replace(Mark::Firing(cut_turn.to_owned(), fired_gen));
                Ok(fired_gen)
            }
            Some(Mark::Waiting { .. } | Mark::Firing(..) | Mark::Ending(_)) => Err("superseded"),
            // The turn that ended before `still_cut` reads its result is a newer one.
            _ if !still_cut(session, cut_turn) => Err("superseded"),
            _ => Err("stopped"),
        }
    }

    /// Drops what is left of the continuation of `cut_turn` that fired as generation `fired_gen`
    /// and did not start its turn. A later fire's mark for the same turn is not its own.
    pub(super) fn clear_fired(&self, session: &Session, cut_turn: &str, fired_gen: u64) {
        let mut pending = session.auto_resume.lock();
        let ours = match pending.as_ref() {
            Some(Mark::Firing(t, g) | Mark::Stopping { turn: t, fired_gen: g, .. }) => {
                t == cut_turn && *g == fired_gen
            }
            Some(Mark::Stopped(t)) => t == cut_turn,
            _ => false,
        };
        if ours {
            pending.take();
        }
    }

    /// Takes the chat's waiting continuation when it still answers for `cut_turn`.
    pub(super) fn take_pending(&self, session: &Session, cut_turn: &str) -> bool {
        let mut pending = session.auto_resume.lock();
        let ours = matches!(pending.as_ref(), Some(Mark::Waiting { turn, .. }) if turn == cut_turn);
        if ours {
            pending.take();
        }
        ours
    }

    /// Sends attempt `attempt` (`cut.prompt_id` is the root prompt) when the chat still ends
    /// on the cut turn.
    pub(super) async fn auto_resume(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cut: CutTurn<'_>,
        attempt: usize,
        gate: Option<(Arc<Notify>, RetryReason)>,
    ) {
        // Transfer replacement can leave this old task alive after the returning journal
        // takes its id. It must neither fire nor record a skip in that new journal.
        // Once a shutdown began (a restart too) it never fires either: starts are fenced, so
        // it would end as a shutdown failure that supersedes the saved schedule. Its wait
        // stays durable, and the next daemon restores it (`restore.rs`).
        if session.replaced.load(std::sync::atomic::Ordering::SeqCst) || self.shutting_down() {
            return;
        }
        let (root, cut_turn) = (cut.prompt_id, cut.turn_id);
        let skipped = |why: &str| json!({"promptId": root, "attempt": attempt, "turnId": cut_turn, "skipped": why});
        let reason =
            super::super::turn_errors::resume_cause(cut.error, cut.error).unwrap_or("transport");
        // What the account's rate limit held queued behind it; it decides below (`rate_hold.rs`).
        let rate = reason == "rate_limit" && Self::rate_held(session);
        let skip = |why: &str| {
            self.append_retry(session, "auto_resume_skipped", skipped(why));
            if reason == "rate_limit" {
                self.lift_rate_hold(session, why);
            }
        };
        // Again: a compaction's continuation comes here straight, and nothing awaits to the fold.
        if let Some(e) = self.phone_as_app_ended(cut.control, cut.device) {
            return self.phone_continuation_ended(session, &cut, attempt, &e, rate);
        }
        let fired_gen = match self.fire_pending(session, cut_turn) {
            Ok(fired_gen) => fired_gen,
            // Stop or close took it, or a newer turn replaced it.
            Err(why) => {
                skip(why);
                return;
            }
        };
        if session.status() == SessionStatus::Closed || session.moving().is_some() {
            self.clear_fired(session, cut_turn, fired_gen);
            skip("closed");
            return;
        }
        if !still_cut_by(session, cut_turn, rate) {
            self.clear_fired(session, cut_turn, fired_gen);
            skip("superseded");
            return;
        }
        // A sustained overload: this attempt runs on a smaller model (`capacity_failover.rs`).
        // Serialize the model change with the prompt that can supersede this attempt.
        if reason == "capacity" {
            let _turn = session.turn_lock.lock().await;
            if session.auto_resume.current(fired_gen)
                && still_cut_by(session, cut_turn, rate)
                && session.status() != SessionStatus::Closed
                && session.moving().is_none()
                && !self.shutting_down()
            {
                self.fail_over_on_capacity(session, root, attempt, cut.error).await;
            }
        }
        let held = self.held_by(session, root, cut_turn);
        // At a rate limit's reset, what queued meanwhile goes in as the one next turn, carrying
        // this continuation's words, instead of a turn of its own before it.
        if rate
            && cut.slash.is_none()
            && self.rate_hold_due(session, &held, continue_text_for(session, cut.error, reason))
        {
            self.clear_fired(session, cut_turn, fired_gen);
            self.append_retry(session, "auto_resume_skipped", skipped("folded"));
            return;
        }
        let mut provenance = json!({"kind": "auto_resume", "promptId": root, "attempt": attempt, "turnId": cut_turn});
        if let Some(from) = cut.from {
            provenance.set("from", json!(from));
        }
        // Whether the attempt reached the chat (its turn started): one refused before that
        // (its folder gone, a dispatch check) leaves no record a watcher hears but this skip.
        let accepted = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let accepted_turn = Arc::new(std::sync::Mutex::new(None::<String>));
        let deferred_busy = Arc::new(std::sync::Mutex::new(None));
        let make_opts = |retry_new_attempt: bool| {
            let accepted = accepted.clone();
            let accepted_turn = accepted_turn.clone();
            let after_turn = if retry_new_attempt {
                accepted_turn.lock().unwrap_or_else(|e| e.into_inner()).clone()
            } else {
                Some(cut_turn.to_owned())
            };
            PromptOptions {
                on_accepted: Some(Box::new(move |value: Value| {
                    accepted.store(true, std::sync::atomic::Ordering::SeqCst);
                    if let Some(turn_id) = value.get("turnId").and_then(Value::as_str) {
                        *accepted_turn.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some(turn_id.to_owned());
                    }
                })),
                prompt_id: Some(format!("{root}{SUFFIX}{attempt}")),
                resend: !retry_new_attempt,
                retry_new_attempt,
                deferred_codex_busy: (!retry_new_attempt).then(|| deferred_busy.clone()),
                control: cut.control,
                trust_gate: cut.trust_gate,
                full_access_device: cut.device.map(str::to_owned),
                provenance: Some(provenance.clone()),
                after_turn: after_turn.or_else(|| Some(cut_turn.to_owned())),
                fired: Some(fired_gen),
                ..PromptOptions::default()
            }
        };
        // A cut `/compact` goes again as itself: the chat still needs compacting.
        let mut text =
            cut.slash.map_or_else(|| continue_text_for(session, cut.error, reason), str::to_owned);
        // A dead agent took the steers it had not read with it (`unread_steers.rs`). A live one
        // still holds them and runs them itself (`carried_turn.rs`).
        if reason == "agent_exited" {
            text = unread_steers::with_unread(text, &self.unread_steers(&session.id, cut_turn));
        }
        let blocks = vec![json!({"type": "text", "text": text})];
        // An agent sent through an earlier daemon's vault egress proxy cannot reach it
        // (`ECONNREFUSED`, or a CA it does not trust): retrying in that process fails the same
        // way every attempt. It ends first, and this prompt starts a fresh one on the same
        // conversation (`stale_host_respawn.rs`).
        // A refused connection that outlived a retry may be a moved proxy port the stale check
        // cannot see: restart the agent on a bounded set of attempts (`stale_host_respawn.rs`).
        self.end_refused_before_retry(session, cut_turn, cut.error, attempt, fired_gen).await;
        let ready = self.prepare_retry_handoff(session, cut_turn, rate, fired_gen).await;
        // A daemon restart restores the existing durable schedule. Do not replace it with
        // a terminal "superseded" just because the old environment was still busy at shutdown.
        if self.shutting_down() || session.replaced.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        if !ready
            || !still_cut_by(session, cut_turn, rate)
            || session.status() == SessionStatus::Closed
            || session.moving().is_some()
        {
            self.finish_auto_resume(
                session,
                &cut,
                attempt,
                &held,
                (Err(superseded()), fired_gen),
                false,
            );
            return;
        }
        // A capacity continuation waits at the family gate only after the quiet handoff. Holding
        // its probe permit while `prepare_retry_handoff` waits would block every other chat in
        // that harness family from probing a recovered provider.
        let _permit = if let Some((_, gate_reason)) = gate.as_ref() {
            let Some(permit) =
                self.capacity_gate_admit(session, cut_turn, *gate_reason, fired_gen).await
            else {
                self.finish_auto_resume(
                    session,
                    &cut,
                    attempt,
                    &held,
                    (Err(superseded()), fired_gen),
                    false,
                );
                return;
            };
            Some(permit)
        } else {
            None
        };
        let mut result =
            self.prompt_with(session, blocks.clone(), "acpmux", false, make_opts(false)).await;
        let codex_busy = match &result {
            Err(error) => {
                super::super::turn_errors::is_codex_turn_already_running(error.code, &error.message)
            }
            Ok(_) => false,
        };
        if codex_busy {
            let reconciliation = match session.child.lock().await.clone() {
                Some(child) => child.reconcile_codex_turn().await,
                None => Err(RpcError::internal("Codex turn reconciliation has no active agent")),
            };
            result = match reconciliation {
                Ok(()) => {
                    let _ = deferred_busy.lock().unwrap_or_else(|p| p.into_inner()).take();
                    self.prompt_with(session, blocks, "acpmux", false, make_opts(true)).await
                }
                Err(error) => {
                    if let Some(deferred) =
                        deferred_busy.lock().unwrap_or_else(|p| p.into_inner()).take()
                    {
                        let mut record = json!({
                            "error": deferred.error.message,
                            "code": deferred.error.code,
                            "turnId": deferred.turn_id,
                            "turnSeq": deferred.turn_seq,
                        });
                        if let Some(o) = record.as_object_mut() {
                            o.extend(crate::recovery::fields(&deferred.error));
                        }
                        self.append(session, "mux", "turn_error", record);
                    }
                    Err(error)
                }
            };
        }
        self.finish_auto_resume(
            session,
            &cut,
            attempt,
            &held,
            (result, fired_gen),
            accepted.load(std::sync::atomic::Ordering::SeqCst),
        );
    }
    /// A prompt can finish after its session was replaced. Serialize its terminal records
    /// and held-queue release with replacement's Stop, just like a waiting timer's records.
    pub(super) fn finish_auto_resume(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cut: &CutTurn<'_>,
        attempt: usize,
        held: &[String],
        (result, fired_gen): (Result<Value, RpcError>, u64),
        accepted: bool,
    ) {
        let (root, cut_turn) = (cut.prompt_id, cut.turn_id);
        self.clear_fired(session, cut_turn, fired_gen);
        // Read before the retry lock: scheduling takes the shutdown plan, then this lock
        // (`before_shutdown`, `set_retry`), so never the other way round.
        let fenced = self.shutting_down()
            && !self.restart_requested.load(std::sync::atomic::Ordering::SeqCst);
        let _pending = session.auto_resume.lock();
        if session.replaced.load(std::sync::atomic::Ordering::SeqCst) || fenced {
            return;
        }
        #[cfg(test)]
        after_finish_replaced_check();
        let notice_result = result.clone();
        let skipped = |why: &str| json!({"promptId": root, "attempt": attempt, "turnId": cut_turn, "skipped": why});
        match result {
            Ok(v) if v.get("stopReason").and_then(Value::as_str) != Some("cancelled") => {
                self.resume_held(session, held);
            }
            Ok(_) => {}
            Err(e) => match e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str) {
                Some(why @ ("auto_resume.superseded" | "auto_resume.stopped")) => {
                    let why = why.trim_start_matches("auto_resume.");
                    self.append(session, "mux", "auto_resume_skipped", skipped(why));
                }
                // Refused before its turn: the row's retry went when it fired.
                _ if !accepted => {
                    tracing::warn!(session = %session.id, attempt, "auto resume refused: {}", e.message);
                    let mut msg = skipped("refused");
                    msg.set("error", json!(e.message));
                    self.append(session, "mux", "auto_resume_skipped", msg);
                }
                // A failure that is itself a transient error scheduled the next attempt.
                _ => tracing::warn!(session = %session.id, attempt, "auto resume: {}", e.message),
            },
        }
        drop(_pending);
        self.inbox_auto_resume_done(session, root, notice_result);
        // A refused retry never reached turn completion. Its model still needs to go back
        // if the retry already installed a provider-requested fallback.
        if !accepted {
            self.restore_capacity_for_generation(session, false, fired_gen);
        }
    }

    /// The prompts `cut_turn` held (its `queue_paused` record), and those the turns it
    /// continues held: back through the earlier attempts at `root` to the turn the connection
    /// first cut. A failed attempt writes no record of its own when the prompts behind it were
    /// already held, so its continuation finds them on the turn before.
    pub(in crate::hub) fn held_by(
        &self,
        session: &Session,
        root: &str,
        cut_turn: &str,
    ) -> Vec<String> {
        let mut paused: HashMap<String, Vec<String>> = HashMap::new();
        // An attempt's turn, and the turn it continues.
        let mut continues: HashMap<String, String> = HashMap::new();
        // Its two kinds only, from the log's copies of them (`store/kind_index.rs`).
        let kinds = ["queue_paused", "user_message"];
        let _ = self.store.scan_kinds(&session.id, &kinds, &mut |e: EventRecord| {
            let Some(turn) = e.msg.get("turnId").and_then(Value::as_str) else { return true };
            match e.kind.as_str() {
                "queue_paused" => {
                    let ids = e.msg.get("held").and_then(Value::as_array).into_iter().flatten();
                    let ids = ids.filter_map(|v| v.as_str().map(str::to_owned)).collect();
                    paused.insert(turn.to_owned(), ids);
                }
                "user_message" => {
                    let p = e.msg.pointer("/_meta/provenance");
                    let field = |k: &str| p.and_then(|p| p.get(k)).and_then(Value::as_str);
                    if field("kind") == Some("auto_resume")
                        && field("promptId") == Some(root)
                        && let Some(cut) = field("turnId")
                    {
                        continues.insert(turn.to_owned(), cut.to_owned());
                    }
                }
                _ => {}
            }
            true
        });
        let (mut held, mut seen) = (Vec::new(), HashSet::new());
        let mut turn = Some(cut_turn);
        while let Some(t) = turn.filter(|t| seen.insert(*t)) {
            for id in paused.get(t).into_iter().flatten() {
                if !held.contains(id) {
                    held.push(id.clone());
                }
            }
            turn = continues.get(t).map(String::as_str);
        }
        held
    }
}
