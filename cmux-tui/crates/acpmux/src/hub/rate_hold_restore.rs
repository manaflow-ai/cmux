//! Part of `rate_hold.rs`: a restart or a takeover reads a chat's rate-limit hold back from its
//! log ([`Hub::restore_rate_hold`]).

use super::*;

/// Whether a hold record names a machine other than this one. A record from before hosts were
/// written names none and holds as before.
fn held_elsewhere(msg: &Value) -> bool {
    msg.get("host").and_then(Value::as_str).is_some_and(|host| host != hold_host())
}

impl Hub {
    /// After a restart or a takeover: the hold, the park and the strikes `session`'s log says it
    /// had, before its queue and its continuation go on (`queue.rs` `resume_restored_as`). A
    /// NIGHTLY update's restart came back with no hold on 2026-11-18, and the chat failed 5 more
    /// turns on the 429. The last of its `rate_limit_*` records says it, read back no further
    /// than a turn that ended well, which cleared them all:
    ///
    /// - `rate_limit_held` before its `until`: held until then, with its own timer; the
    ///   continuation the restore arms takes the hold over. Past it, nothing holds.
    /// - `rate_limit_parked`: parked, no timer and no turn, until a retry or the person's own
    ///   prompt; its notice counts as sent then.
    /// - `rate_limit_lifted`, `rate_limit_unparked`: nothing holds.
    ///
    /// Each carries the strikes, which carry over. A `prompt_refused` back to that completed turn
    /// that names the hold's cut turn ([`CUT_TURN`]), before or after the last record, is its
    /// continuation, refused unsent when the Full access of the phone that sent the turn ended
    /// (`compact_first.rs` `phone_continuation_ended`): as before the restart, no turn carries
    /// its words ([`RateHold::alone`]).
    pub(in crate::hub) fn restore_rate_hold(self: &Arc<Self>, session: &Arc<Session>) {
        let hold = &session.rate_hold;
        if hold.restored.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let kinds: [&[u8]; 6] = [
            b"rate_limit_held",
            b"rate_limit_parked",
            b"rate_limit_lifted",
            b"rate_limit_unparked",
            b"turn_result",
            b"prompt_refused",
        ];
        let (mut last, mut refused) = (None, Vec::new());
        // Every kind it reads is in the log's kind copies (`store/kind_index.rs`): a chat with no
        // completed turn near its end reads its copies, not its whole log back from the end, at
        // every start (ask-5136ca7948).
        let scanned = self.store.scan_back_indexed(
            &session.id,
            0,
            u64::MAX,
            &|_, kind| !kinds.contains(&kind),
            &mut |e: EventRecord| {
                match e.kind.as_str() {
                    "turn_result" => {
                        return e.msg.get("status").and_then(Value::as_str) != Some("completed");
                    }
                    // Also one older than the newest record (refused, then the person's Stop
                    // parked the chat): a turn's id is its own, and a refusal ended its
                    // continuation for good.
                    "prompt_refused" => {
                        refused
                            .extend(e.msg.get(CUT_TURN).and_then(Value::as_str).map(str::to_owned));
                    }
                    _ => {
                        last.get_or_insert(e);
                    }
                }
                true
            },
        );
        let (Ok(()), Some(last)) = (scanned, last) else { return };
        // A hold another machine wrote is its login's limit, not this machine's: a chat moved
        // to a Cloud machine answers on the team's gateway there, so it starts unheld.
        if held_elsewhere(&last.msg) {
            tracing::info!(session = %session.id, kind = %last.kind, "rate hold of another machine not restored");
            return;
        }
        let strikes = |default: u32| {
            last.msg
                .get("strikes")
                .and_then(Value::as_u64)
                .map_or(default, |n| u32::try_from(n).unwrap_or(u32::MAX))
        };
        let turn = last.msg.get("turnId").and_then(Value::as_str).map(str::to_owned);
        let refused = turn.as_ref().is_some_and(|t| refused.contains(t));
        let mut lift = None;
        let spawn = {
            let mut s = hold.lock();
            // Live since: a hold this daemon set already is newer than its log.
            if s.until.is_some() || s.parked.is_some() || s.strikes > 0 {
                return;
            }
            match last.kind.as_str() {
                "rate_limit_parked" => {
                    s.strikes = strikes(PARK_AFTER);
                    s.parked = Some(last.at);
                    s.noticed_at = Some(last.at);
                    s.until = Some(u64::MAX);
                    (s.turn, s.refused) = (turn, refused);
                    // Its strikes parked it, not a person's Stop: it lifts itself as before.
                    s.lifts_itself = last.msg.get("why").and_then(Value::as_str) != Some("stopped");
                    lift = s.lifts_itself.then_some(last.at);
                    false
                }
                "rate_limit_held" => {
                    s.strikes = strikes(0);
                    let until = last.msg.get("until").and_then(Value::as_u64);
                    match until.filter(|u| *u > now_ms()) {
                        Some(until) => {
                            s.until = Some(until);
                            (s.turn, s.refused) = (turn, refused);
                            !std::mem::replace(&mut s.timer, true)
                        }
                        None => false,
                    }
                }
                _ => {
                    s.strikes = strikes(0);
                    false
                }
            }
        };
        if spawn {
            self.spawn_rate_hold_timer(session);
        }
        if let Some(parked_at) = lift {
            self.spawn_park_lift(session, parked_at);
        }
    }
}
