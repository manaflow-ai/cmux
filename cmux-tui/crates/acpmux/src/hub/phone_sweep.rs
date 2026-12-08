//! Part of `Hub` (declared in `remote_floor.rs`). What the phone served as the app sent that has
//! not run yet ends with that phone's Full access. When the person turns it off or removes the
//! phone, every chat's policies are held again (`policy_mode.rs` `hold_policies_again`), and with
//! them [`Hub::sweep_phone_work`] refuses it (`remote.full_access_ended`) now, not when it would
//! have run:
//!
//! - the phone's turn that runs now, in any mode (`remote_floor_cancel`);
//! - its queued prompts, and its steers queued for a turn that had not shown yet
//!   (`steer_on_start`): out of the queue (`queue_removed` with the reason), each call answering
//!   the refusal;
//! - its steers the agent has not read: taken back (`MUX_STEER_WITHDRAW`), as the person's X takes
//!   one back (`queue_edit.rs`), so none starts a turn of its own later (`carried_turn.rs`);
//! - its messages a bridged chat's rate-limit hold keeps (`bridge_hold.rs`);
//! - the continuation of its cut turn that waits for its retry ([`Hub::phone_wait`]): woken now,
//!   its dispatch refuses it.
//!
//! Each is still checked again as it would run (`Hub::phone_as_app_ended`): one this misses (a
//! race with the change, a steer the agent read meanwhile and carries) is refused there.

use crate::hub::{Control, Hub, Session};
use crate::rpc::method;
use serde_json::json;
use std::sync::{Arc, LazyLock, Mutex, PoisonError, Weak};
use tokio::sync::Notify;

/// A continuation waiting for its retry that the phone served as the app sent ([`Hub::phone_wait`]).
struct Wait {
    session: Weak<Session>,
    control: Control,
    device: String,
    wake: Weak<Notify>,
}

static WAITS: LazyLock<Mutex<Vec<Wait>>> = LazyLock::new(Default::default);

fn waits() -> std::sync::MutexGuard<'static, Vec<Wait>> {
    let mut all = WAITS.lock().unwrap_or_else(PoisonError::into_inner);
    // A continuation that ran or was stopped drops its wake.
    all.retain(|w| w.wake.strong_count() > 0 && w.session.strong_count() > 0);
    all
}

impl Hub {
    /// The continuation of a cut turn of `session` that `device` sent under `control` waits for
    /// its retry on `wake` (`auto_resume.rs`): a Local one of the phone served as the app wakes
    /// as soon as that phone's Full access ends ([`Self::sweep_phone_work`]), and its dispatch
    /// refuses it. Already ended: woken now.
    pub(in crate::hub) fn phone_wait(
        &self,
        session: &Arc<Session>,
        control: Control,
        device: Option<&str>,
        wake: &Arc<Notify>,
    ) {
        let Some(device) = device.filter(|_| control == Control::Local) else { return };
        if self.phone_as_app_ended(control, Some(device)).is_some() {
            wake.notify_one();
            return;
        }
        waits().push(Wait {
            session: Arc::downgrade(session),
            control,
            device: device.to_owned(),
            wake: Arc::downgrade(wake),
        });
    }

    /// Refuses now, in every chat, what the phone served as the app sent that has not run and
    /// that its Full access no longer covers ([module docs](self)).
    pub(in crate::hub) fn sweep_phone_work(self: &Arc<Self>) {
        for s in self.sessions() {
            if let Some(turn) = s.turn() {
                self.phone_turn_ended(&s, &turn);
            }
            self.refuse_queued_ended(&s);
            self.withdraw_steers_ended(&s);
            self.refuse_held_ended(&s);
        }
        // Taken out under the table's lock, checked outside it.
        let candidates: Vec<(Arc<Session>, Control, String, Arc<Notify>)> = waits()
            .iter()
            .filter_map(|w| {
                Some((w.session.upgrade()?, w.control, w.device.clone(), w.wake.upgrade()?))
            })
            .collect();
        // Only this hub's chats: another hub (a test's) has its own pairing.
        let mine = self.sessions();
        for (session, control, device, wake) in candidates {
            let ours = mine.iter().any(|s| Arc::ptr_eq(s, &session));
            if ours && self.phone_as_app_ended(control, Some(&device)).is_some() {
                wake.notify_one();
            }
        }
    }

    /// The queued prompts of `session` that the phone's Full access no longer covers leave the
    /// queue, refused: each one's call answers the refusal, as one an inbox digest took answers
    /// that digest's turn (`queue.rs` `gone_reply`). One whose sender is unknown stays, held for
    /// the person (`phone_sender.rs`).
    fn refuse_queued_ended(&self, session: &Arc<Session>) {
        let ended: Vec<_> = session
            .queue
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .filter(|q| !q.sender_unknown())
            .filter_map(|q| {
                let e =
                    self.phone_as_app_ended(q.run.control, q.run.full_access_device.as_deref())?;
                Some((q.prompt_id.clone(), q.turn_id.clone(), q.joined.clone(), e))
            })
            .collect();
        for (prompt_id, turn_id, joined, e) in ended {
            let reason = e.data.as_ref().and_then(|d| d["reason"].as_str()).map(str::to_owned);
            let answer = tokio::sync::watch::channel(Some(Err(e))).1;
            let ours = answer.clone();
            let refused =
                crate::hub::digest::Joined { prompt_id: prompt_id.clone(), turn_id, answer };
            *joined.lock().unwrap_or_else(PoisonError::into_inner) = Some(refused);
            if !self.remove_queued_because(session, &prompt_id, reason.as_deref()) {
                // Its turn took it meanwhile, and its dispatch refuses it; or a digest took it and
                // set its own answer.
                let mut joined = joined.lock().unwrap_or_else(PoisonError::into_inner);
                if joined.as_ref().is_some_and(|j| j.answer.same_channel(&ours)) {
                    *joined = None;
                }
            }
        }
    }

    /// The steers of `session` its agent has not read whose sender's Full access ended are taken
    /// back: none goes into the turn now, nor starts one of its own later (`carried_turn.rs`). The
    /// steer's own call records it (`steer_end.rs`, `steer_withdrawn`). One the agent read
    /// meanwhile went into the turn it was sent to, as any steer does.
    fn withdraw_steers_ended(self: &Arc<Self>, session: &Arc<Session>) {
        let ended: Vec<String> = {
            let now = session.steer_now.lock().unwrap_or_else(PoisonError::into_inner);
            let ended = |id: &&String| {
                now.sent.get(*id).is_some_and(|s| {
                    self.phone_as_app_ended(s.control, s.device.as_deref()).is_some()
                })
            };
            now.waiting.keys().filter(ended).cloned().collect()
        };
        if ended.is_empty() {
            return;
        }
        let session = session.clone();
        self.scope.spawn_until_cancelled("phone-steer-withdraw", async move {
            let child = session.child.lock().await.clone();
            let sid = session.read_meta(|m| m.agent_session_id.clone());
            let (Some(child), Some(sid)) = (child, sid) else { return };
            for id in ended {
                let params = json!({"sessionId": sid, "promptId": id});
                let _ = child.request(method::MUX_STEER_WITHDRAW, params).await;
            }
        });
    }
}
