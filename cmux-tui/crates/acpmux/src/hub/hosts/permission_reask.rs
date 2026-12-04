//! Re-asking a permission prompt the previous daemon showed, after adoption (part of `hub/hosts.rs`).

use super::*;

impl Hub {
    /// A permission prompt the previous daemon showed: keep the same id so a
    /// client answers it as before, and answer the agent's original request.
    /// `asked`: the permission epoch and turn its previous answer was sent under; a stop or a
    /// new turn since cancels it instead (review 86 of #23322).
    pub(in crate::hub) async fn reregister_permission(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        agent_request_id: Value,
        permission_id: String,
        mut request: Value,
        incarnation: &str,
        asked: Option<(u64, Option<String>)>,
    ) {
        // A record from a daemon without question normalization gets it here,
        // so its answers are checked like a new ask's.
        super::questions::normalize(&mut request, Self::preview_format(session));
        // The display line is acpmux's own, worked out again (`permissions/display.rs`): never
        // one the record held.
        self.stamp_permission_display(session, &mut request);
        let (tx, rx) = oneshot::channel();
        let decision_nonce = super::person::new_nonce();
        let key =
            super::permission_groups::AgentRequestKey::new(Some(incarnation), &agent_request_id);
        let asked = {
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            let stopped = asked.as_ref().is_some_and(|(epoch, turn)| {
                session.permission_epoch.load(Ordering::SeqCst) != *epoch
                    || super::permissions::stale_turn(session, turn)
            });
            if stopped || state.cancelled_requests.remove(&key) {
                None
            } else {
                // The epoch and turn it is asked under, read under the lock a Stop takes: an
                // answer to it that is cut is asked again only while they hold (review 88 of
                // #23322).
                let asked = asked.unwrap_or_else(|| {
                    let epoch = session.permission_epoch.load(Ordering::SeqCst);
                    (epoch, session.turn().map(|t| t.turn_id))
                });
                state.pending.insert(
                    permission_id.clone(),
                    PendingPermission {
                        // The agent's own ask, judged like a fresh one (a re-adopted AskUserQuestion).
                        ancestor_may_answer: super::questions::ancestor_answerable(&request, true),
                        request: request.clone(),
                        reply: tx,
                        decision_nonce: decision_nonce.clone(),
                        // Settled by the task below, from a turn or none (`status_after_ask`).
                        prev_status: SessionStatus::Waiting,
                        agent_request: Some(agent_request_id.clone()),
                        agent_host_incarnation: Some(incarnation.to_owned()),
                    },
                );
                Some(asked)
            }
        };
        // Withdrawn by the agent, or cancelled by a stop or a new turn since its previous answer.
        let Some(asked) = asked else {
            let outcome = json!({"outcome": "cancelled"});
            self.append(
                session,
                "mux",
                "permission_decision",
                json!({"permissionId": permission_id, "outcome": outcome}),
            );
            let _ = child.respond(agent_request_id.clone(), Ok(permission_answer(outcome))).await;
            self.finish_agent_request(session, &agent_request_id, Some(incarnation));
            return;
        };
        // The prompt's new nonce under this daemon run, for a relayed allow
        // (`person.rs`): clients get it as `_acpmux/permission_pending`.
        self.append(
            session,
            "mux",
            "permission_reissued",
            json!({"permissionId": permission_id, "decisionNonce": decision_nonce,
                   "personInstance": self.person.instance(), "request": request.clone(),
                   "agentRequestId": agent_request_id.clone()}),
        );
        self.set_waiting(session, super::WaitReason::of_request(&request));
        // A chat restored as Waiting changes no status here, so its parent's count of asks below
        // is decided now: a new daemon starts every count at none (`asks_below.rs`).
        self.refresh_parent_asks_below(session);
        let hub = self.clone();
        let s = session.clone();
        let c = child.clone();
        let incarnation = incarnation.to_owned();
        tokio::spawn(async move {
            let mut outcome = rx.await.unwrap_or_else(|_| json!({"outcome": "cancelled"}));
            // Who answered, beside the outcome as an ask logs it, so the next restart knows an
            // ancestor's answer; never sent to the agent (review 84 of #23322).
            let answered_by = outcome.as_object_mut().and_then(|o| o.remove(ANSWERED_BY_SLOT));
            let mut decision = json!({"permissionId": permission_id, "outcome": outcome.clone()});
            if let Some(by) = answered_by {
                decision.set("answeredBy", by);
            }
            hub.append(&s, "mux", "permission_decision", decision);
            {
                let state = s.permissions.lock().unwrap_or_else(|e| e.into_inner());
                hub.settle_after_ask(&s, &state, || {
                    if s.turn().is_some() {
                        super::NotWaiting::Running
                    } else {
                        super::NotWaiting::Ready
                    }
                });
            }
            // An ancestor's answer: written under its fence (`subsession_answer.rs`).
            let fence = hub
                .answer_fences
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .remove(&permission_id);
            let asked = Some(asked);
            let answer = Ok(permission_answer(outcome));
            let _ = c.respond_fenced(agent_request_id.clone(), answer, fence.as_ref()).await;
            if let Some(fence) = fence {
                // Finished once the fence settles (`ask_again_once_cut`).
                let again = (agent_request_id, permission_id, request, incarnation, asked);
                hub.ask_again_once_cut(&s, &c, fence, again);
            } else {
                hub.finish_agent_request(&s, &agent_request_id, Some(&incarnation));
            }
        });
    }

    /// An ancestor's answer to the prompt `permission_id`, sent under `fence`: once an off push
    /// cut it while queued it never reaches the agent, which still waits, so the prompt is asked
    /// again (review 84 of #23322), unless a stop or a new turn since `again.4`, or the agent's
    /// withdrawal, cancelled it. The agent's request stays open until the fence settles, so a
    /// withdrawal while the answer waits is kept for the ask again (review 88, round 7); it is
    /// finished here, or by the ask again.
    pub(super) fn ask_again_once_cut(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        fence: crate::agent::Fence,
        again: ReAsk,
    ) {
        let (hub, s, c) = (self.clone(), session.clone(), child.clone());
        // task-owner: ends once its writer takes the answer or it is cut: only a queued one can
        // be (review 88 of #23322).
        tokio::spawn(async move {
            fence.taken().await;
            // A writer that stopped cuts what it still had: its agent is gone and asks nothing.
            // Asked again only of the agent that asked it, while it still has the session: a
            // failover's agent starts its request ids over (review 130 of #23322).
            let (id, permission_id, request, incarnation, asked) = again;
            let asking = s.child.lock().await.as_ref().is_some_and(|now| Arc::ptr_eq(now, &c));
            if fence.is_cut() && asking && c.is_alive().await {
                hub.reregister_permission(&s, &c, id, permission_id, request, &incarnation, asked)
                    .await;
            } else {
                hub.finish_agent_request(&s, &id, Some(&incarnation));
            }
        });
    }
}
