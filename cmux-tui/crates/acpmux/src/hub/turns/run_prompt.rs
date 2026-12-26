//! A prompt's way to its turn: `run_prompt`, a joined run and a cloud execution's end (part of `hub/turns.rs`).

use super::*;

impl Hub {
    pub(in crate::hub) async fn run_prompt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: Vec<Value>,
        client: &str,
        steer: bool,
        opts: PromptOptions,
    ) -> Result<Value, RpcError> {
        self.check_particle_policy(session).await?;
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

    /// Refuses a prompt of a chat that runs Particle's inference while a policy turns it off
    /// (`particle_lock.rs`): the chat may have started before the policy.
    async fn check_particle_policy(&self, session: &Session) -> Result<(), RpcError> {
        if !crate::particle_lock::off() {
            return Ok(());
        }
        let meta = session.meta();
        let reported = meta.models.as_ref().and_then(|m| m.get("currentModelId"));
        let option =
            super::super::model_options::model_config_option(meta.config_options.as_deref())
                .and_then(|o| o.get("currentValue"));
        let model = option.or(reported).and_then(Value::as_str).or(meta.model_request.as_deref());
        match self.config.read().await.harnesses.get(&meta.harness) {
            Some(profile) => crate::particle_lock::check(&meta.harness, profile, model),
            None => model.map_or(Ok(()), crate::particle_lock::check_model),
        }
    }

    /// A prompt's setup up to its acceptance, bounded (`prompt_admission.rs`): it waits for admission
    /// and holds it a bounded time, and a prompt someone waits on that has no answer by its due
    /// time goes into the queue durably, accepted as queued, its setup dropped. A prompt the
    /// queue holds already takes no admission.
    pub(super) async fn run_prompt_joined(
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
        let unanswered = Unanswered::of(&blocks, client, steer, &mut opts);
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
