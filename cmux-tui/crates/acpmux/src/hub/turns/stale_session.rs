//! Single-attempt recovery when `session/prompt` returns `-32002 Session not found` on an
//! existing live child (part of `hub/turns.rs`).

use super::*;

/// The chat's transcript as a rehydrated agent's first prompt gets it, under the note its session
/// holds (`Session::rehydrate_note`, a fork onto another harness), else the restore's own.
pub(super) fn restored_transcript(session: &Session, transcript: &str) -> Value {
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

pub(super) struct StaleSessionRecovery<'a> {
    pub(super) session: &'a Arc<Session>,
    pub(super) child: &'a mut Arc<ChildAgent>,
    pub(super) agent_sid: &'a str,
    pub(super) resumed: bool,
    pub(super) stops: u64,
    pub(super) cancels: u64,
    pub(super) control: Control,
    pub(super) cloud_mobile: bool,
    pub(super) trust_gate: bool,
    pub(super) device: Option<&'a str>,
    pub(super) prompt_id: &'a str,
    pub(super) turn_id: &'a str,
    pub(super) turn_seq: u64,
    pub(super) client: &'a str,
    pub(super) run: &'a Arc<crate::hub::queue::PromptRun>,
    pub(super) provenance: Option<&'a Value>,
    pub(super) relay: bool,
    pub(super) person: bool,
    pub(super) rules_owed: bool,
    pub(super) confirm_team_write: bool,
    pub(super) team_enabled: bool,
    pub(super) team_messages: &'a [(String, String)],
    pub(super) team_prompt_ids: &'a [String],
    pub(super) pushed: &'a Option<String>,
    pub(super) blocks: &'a mut Vec<Value>,
    pub(super) told: &'a mut crate::hub::forum::ForumTurn,
    pub(super) family_gate: &'a mut Option<crate::hub::full_access_bound::FamilyHold>,
}

impl Hub {
    /// If `result` is a `-32002 Session not found` error on a live child before any turn work ran
    /// (and the turn was not stopped or shutting down), detaches the stale child while keeping the
    /// turn open, starts a fresh child (resuming the conversation or falling back to `session/new`
    /// + `<restored_transcript>` rehydration), and retries the prompt once.
    pub(super) async fn maybe_recover_missing_agent_session(
        self: &Arc<Self>,
        result: &mut Result<Value, RpcError>,
        ctx: StaleSessionRecovery<'_>,
    ) {
        let error_message = match result.as_ref() {
            Err(e)
                if !ctx.resumed
                    && crate::turn_errors::is_missing_agent_session(e)
                    && ctx.session.stops.load(Ordering::SeqCst) == ctx.stops
                    && ctx.session.cancels.load(Ordering::SeqCst) == ctx.cancels
                    && !crate::hub::stop_cause::settles(ctx.session, ctx.turn_id)
                    && !self.shutting_down()
                    && !ctx.child.ended_on_purpose() =>
            {
                e.message.clone()
            }
            _ => return,
        };
        Self::drain_inbound(ctx.session).await;
        if self.unstored_turn_worked(ctx.session, &error_message) {
            return;
        }
        *result = self.recover_missing_agent_session(ctx, &error_message).await;
    }

    async fn recover_missing_agent_session(
        self: &Arc<Self>,
        ctx: StaleSessionRecovery<'_>,
        error_message: &str,
    ) -> Result<Value, RpcError> {
        let StaleSessionRecovery {
            session,
            child,
            agent_sid,
            resumed: _,
            stops,
            cancels,
            control,
            cloud_mobile,
            trust_gate,
            device,
            prompt_id,
            turn_id,
            turn_seq,
            client,
            run,
            provenance,
            relay,
            person,
            rules_owed,
            confirm_team_write,
            team_enabled,
            team_messages,
            team_prompt_ids,
            pushed,
            blocks,
            told,
            family_gate,
        } = ctx;
        tracing::warn!(
            session = %session.id,
            agent_session = %agent_sid,
            "session/prompt returned missing session ({error_message}); detaching stale child and recovering once"
        );
        child.retire();
        if let Some(old) = session.child.lock().await.as_ref() {
            old.retire();
        }
        self.append(
            session,
            "mux",
            "stale_session_recovery",
            json!({"agentSessionId": agent_sid, "error": error_message, "turnId": turn_id}),
        );
        self.hold_stalled_count(session);
        self.detach_child_keeping_turn(session).await;
        self.resume_before_turn();
        self.set_status(session, NotWaiting::Running);
        let control = session.turn().map_or(control, |t| t.control);
        let recovered = match Box::pin(self.child_for_since(session, stops)).await {
            Ok(child2) => Box::pin(self.check_local_subscription_child(session, &child2))
                .await
                .map(|()| child2),
            Err(e) => Err(e),
        };
        let refusal = match &recovered {
            Ok(_) => match self
                .check_dispatch(
                    session,
                    control,
                    cloud_mobile,
                    trust_gate,
                    device,
                    prompt_id,
                    turn_id,
                    client,
                    run.provenance.as_ref(),
                )
                .await
            {
                Ok(()) => match self.family_gate(session, run.provenance.as_ref()).await {
                    Ok(hold) => {
                        *family_gate = hold;
                        None
                    }
                    Err(e) => Some(e),
                },
                Err(e) => Some(e),
            },
            Err(_) => None,
        };
        match (recovered, refusal) {
            (Ok(_), Some(e)) => Err(e),
            (Ok(child2), None) => {
                *child = child2.clone();
                let lifted_recovery = person && child2.person_turn(true).await;
                let rules_owed_here = !relay && !rules_owed && control != Control::Web && {
                    let m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                    !m.cmux_rules_in_transcript
                        && crate::context_inventory::append_owed_rules(
                            m.cmux_context.as_deref(),
                            m.spawn_argv.as_deref(),
                            m.rules_in_session(),
                            blocks,
                        )
                };
                let rules_in_message = rules_owed || rules_owed_here;
                if !relay
                    && self.take_rehydrate_and_save(session)
                    && let Some(transcript) = self.transcript(session, REPLAY_CHARS, prompt_id)
                {
                    blocks.insert(0, restored_transcript(session, &transcript));
                    *told = self.forum_retell(session, pushed.clone(), blocks).await;
                }
                self.reset_stream(session);
                self.set_status(session, NotWaiting::Running);
                let result = match session.read_meta(|m| m.agent_session_id.clone()) {
                    Some(sid2) => {
                        let wire = agent_blocks(self, session, blocks).await.and_then(|w| {
                            self.phone_as_app_ended(control, device).map_or(Ok(w), Err)
                        });
                        let stopped = session.cancels.load(Ordering::SeqCst) != cancels
                            || session.stops.load(Ordering::SeqCst) != stops
                            || crate::hub::stop_cause::settles(session, turn_id);
                        let fence =
                            family_gate.take().map(|hold| self.hold_until_written(session, hold));
                        let _unsent = crate::agent::CutOnDrop(fence.as_ref());
                        match wire {
                            Err(e) => Err(e),
                            Ok(_) if stopped => Err(stopped_before_prompt()),
                            Ok(wire) => {
                                let hook = crate::hub::steer_end::agent_prompt_hook(
                                    session,
                                    &child2,
                                    crate::hub::prompt_sender::run_params(
                                        &sid2,
                                        json!(wire),
                                        run,
                                        provenance,
                                        relay,
                                    ),
                                    turn_id,
                                    false,
                                    false,
                                    fence.as_ref(),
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
                                        self.mark_team_messages(session, team_messages);
                                        if team_enabled {
                                            self.mark_team_work(session, team_prompt_ids);
                                        }
                                        self.watch_stalled_turn(session, None);
                                        self.inbox_prompt_written(session, prompt_id);
                                        self.codex_goal_after_prompt(session, &child2, &sid2);
                                        self.title_after_prompt(session);
                                    },
                                );
                                self.unless_phone_ended(control, device, hook).await
                            }
                        }
                    }
                    None => Err(RpcError::internal("no agent session")),
                };
                if lifted_recovery {
                    child2.person_turn(false).await;
                }
                result
            }
            (Err(e2), _) => {
                self.set_status(session, NotWaiting::Running);
                Err(e2)
            }
        }
    }
}
