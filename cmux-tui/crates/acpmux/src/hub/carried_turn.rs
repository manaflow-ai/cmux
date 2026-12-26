//! Part of `Hub`; see `hub/mod.rs`. A turn ends when its agent ends it (Leo, 2026-10-29: "why
//! are you still depicted as thinking for 11 hours? This feels like we're not reading
//! the data correctly. Because you're, like, you clearly just ended some turns, and it
//! still shows this.").
//!
//! Claude Code runs a steer it had not read when its turn ended as a turn of its own. Its
//! adapter now answers the turn's prompt at that end, marked `_meta.claude.carried: {seq,
//! promptIds}` (claude_stdio `carry.rs`): the turn ends there, and the next one starts at once,
//! with its own turnId and startedAt, for the turn Claude Code runs now. Its prompt is the first
//! steer it carried, its `turn_started` names them all (`carried`), and its task holds the turn
//! lock like any turn's: queued prompts wait for it, steers go into it. Its `session/prompt`
//! (`_meta.carried: true`) writes nothing; the adapter answers it at that turn's result, which
//! may carry again. A steer read after the carry names the turn it went into (`turnId` in its
//! answer), so a send that waits answers with that turn's reply (`cli/steer_reply.rs`).
//!
//! Only Claude's adapter carries: codex-acp folds a steer into the running turn
//! (`steer_end.rs`), unchanged.

use super::subsession_runs::RunSlot;
use super::*;
use std::sync::atomic::Ordering;

/// A steer as it was sent (`steer_end.rs`): what the turn it starts shows, when its agent reads
/// it after the turn it was steered into ended.
#[derive(Debug, Clone)]
pub(super) struct SteerSent {
    pub(super) client: String,
    pub(super) text: String,
    /// The line it leaves on the summary as the turn it starts (`prompt_line.rs`).
    pub(super) line: String,
    pub(super) control: Control,
    /// Returning this agent message unread needs the live harness to confirm withdrawal.
    pub(super) needs_withdrawal: bool,
    /// What a continuation of the turn it starts needs (`auto_resume.rs`).
    pub(super) continues: Continues,
    /// The paired device that sent it (`PromptOptions::full_access_device`), for the turn it
    /// starts if its agent reads it after the turn it was checked against ended.
    pub(super) device: Option<String>,
}

/// What a cut carried turn's continuation needs, as a prompt's own turn has it (`turns.rs`
/// `CutTurn`): the family sender its first steer spoke for, and its trust gate. And whether it
/// runs on lane reports only, as a prompt's turn may (`lane_reports.rs`): then it reports nothing.
#[derive(Debug, Clone, Default)]
pub(super) struct Continues {
    pub(super) from: Option<String>,
    pub(super) trust_gate: bool,
    /// A steer's: it is a lane report. A carried turn's: every steer it carried is one.
    pub(super) reports: bool,
    /// A trigger-originated turn stays quiet across Claude's carried steers.
    pub(super) trigger: bool,
    /// A steer's: its provenance. A carried turn's: its steers' provenances as one turn of
    /// messages (`digest.rs` `DIGEST_KIND`), which names the subagent of the lane's parent that
    /// asked for the turn (`lane_report_subagents.rs`), so its report goes to that subagent.
    pub(super) asked: Option<Value>,
}

/// An answer that ended its turn while the agent runs on with steers it read after.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Carried {
    /// The agent's count of its carries.
    pub(super) seq: u64,
    /// The steers carried (their prompt ids), oldest first.
    pub(super) prompt_ids: Vec<String>,
}

/// The turn that takes a turn's place as it ends (`Hub::next_carried`).
pub(super) struct NextTurn {
    pub(super) carried: Carried,
    pub(super) next: TurnInfo,
    pub(super) continues: Continues,
}

/// The carried turns' successions kept with no steer waiting (`trim_successors`), for a Stop
/// that saw a turn a few carries back.
const SUCCESSORS_KEPT: usize = 64;

/// The most kept while steers wait: each carry reads at least one of them, so this bounds only
/// a chat sent more steers in one turn than this.
const SUCCESSORS_MAX: usize = 100_000;

/// Drops the successions no waiting steer can name.
pub(super) fn trim_successors(successors: &mut std::collections::VecDeque<(String, String)>) {
    while successors.len() > SUCCESSORS_KEPT {
        successors.pop_front();
    }
}

/// The carries' turns a session keeps for the steers read in them: only the newest can still be
/// read in, but a steer's answer may be handled after a few more turns went by.
const CARRIES_KEPT: usize = 64;

/// How long a steer read after a carry waits for its turn to be named: the turn that carried
/// it names the next one before it ends, so this is only a bound.
const CARRIED_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

/// The carry an agent's answer reports (`_meta.claude.carried`), if any. A failed turn carries
/// nothing.
pub(super) fn carried(result: &Result<Value, RpcError>) -> Option<Carried> {
    let carried = result.as_ref().ok()?.pointer("/_meta/claude/carried")?;
    let seq = carried.get("seq").and_then(Value::as_u64)?;
    let ids = carried.get("promptIds").and_then(Value::as_array);
    let prompt_ids = ids
        .map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    Some(Carried { seq, prompt_ids })
}

/// The carry a steer's `steered` answer names: it was read after the turn it was steered into
/// ended.
pub(super) fn steer_carry(answer: &Result<Value, RpcError>) -> Option<u64> {
    answer.as_ref().ok()?.pointer("/_meta/claude/carried").and_then(Value::as_u64)
}

impl NextTurn {
    /// The ended turn's `turn_result` names the turn it carried into (`carriedTo`), so a restart
    /// before that turn's `turn_started` still runs it (`Hub::recover_carried`).
    /// `control` is the turn's as it is now: a Web steer may have raised it (`check_steer`).
    /// `device`: its sender as `Hub::recorded_device` keeps it.
    pub(super) fn record(&self, control: Control, device: Value) -> Value {
        let t = &self.next;
        json!({
            "turnId": t.turn_id,
            "promptId": t.prompt_id,
            "prompt": t.prompt_preview,
            "promptLine": t.masked_preview,
            "client": t.client,
            "control": control.as_str(),
            "trustGate": self.continues.trust_gate,
            "reportsOnly": self.continues.reports,
            "trigger": self.continues.trigger,
            "seq": self.carried.seq,
            "promptIds": self.carried.prompt_ids,
            "device": device,
        })
    }

    /// The turn a `turn_result`'s `carriedTo` names ([`NextTurn::record`]), its sender read back
    /// by `hub` as of `at`, when that `turn_result` was logged (`Hub::logged_device`): a phone
    /// removed since is no longer its sender, one removed before it and paired again still is.
    pub(super) fn from_record(record: &Value, hub: &Hub, at: u64) -> Option<Self> {
        let text = |k: &str| record.get(k).and_then(Value::as_str).map(str::to_owned);
        let ids = record.get("promptIds").and_then(Value::as_array);
        let carried = Carried {
            seq: record.get("seq").and_then(Value::as_u64)?,
            prompt_ids: ids
                .map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default(),
        };
        let control = Control::from_recorded(record.get("control").and_then(Value::as_str));
        let (client, prompt) =
            (text("client").unwrap_or_default(), text("prompt").unwrap_or_default());
        // Its line as the turn showed it (`prompt_line.rs`); an older record has none.
        let (turn_id, prompt_id) = (text("turnId")?, text("promptId")?);
        let mut next = match text("promptLine") {
            Some(line) => {
                TurnInfo::prompted_as(&client, &prompt, &turn_id, &prompt_id, control, &line)
            }
            None => TurnInfo::prompted(&client, &prompt, &turn_id, &prompt_id, control),
        };
        let flag = |k: &str| record.get(k).and_then(Value::as_bool).unwrap_or(false);
        next.trigger = flag("trigger");
        next.device = hub.logged_phone(control, text("device").as_deref(), at);
        let continues = Continues {
            from: None,
            trust_gate: flag("trustGate"),
            reports: flag("reportsOnly"),
            trigger: flag("trigger"),
            asked: None,
        };
        Some(Self { carried, next, continues })
    }
}

impl Hub {
    /// The turn that takes `turn_id`'s place as it ends, when the agent's `result` carried
    /// steers and `turn_id` is still the session's turn (a detached one carries nothing), boxed.
    pub(super) fn next_carried(
        &self,
        session: &Session,
        turn_id: &str,
        result: &Result<Value, RpcError>,
    ) -> Option<Box<NextTurn>> {
        self.next_carried_as(session, turn_id, result, None)
    }

    /// Recovery may already have a durable steer naming the successor
    /// before the predecessor's turn_result made the handoff durable.
    pub(super) fn next_carried_as(
        &self,
        session: &Session,
        turn_id: &str,
        result: &Result<Value, RpcError>,
        successor: Option<String>,
    ) -> Option<Box<NextTurn>> {
        let carried = carried(result)?;
        // Also while the daemon stops: the turn's end names the next one, which the next daemon
        // runs on (`recover_carried`).
        let running = session.turn().filter(|t| t.turn_id == turn_id)?;
        let (next, continues) = self.carried_turn_as(session, Some(&running), &carried, successor);
        Some(Box::new(NextTurn { carried, next, continues }))
    }

    /// The turn after `from` (the session's turn still) for what `carried` names: a new turn id,
    /// the first carried steer as its prompt, and a Web turn if any of them, or `from`, was one.
    /// The new turn is named for the carry before `from` ends (`carried_into`).
    #[cfg(all(test, acpmux_tests_hub))]
    pub(super) fn carried_turn(
        &self,
        session: &Session,
        from: Option<&TurnInfo>,
        carried: &Carried,
    ) -> (TurnInfo, Continues) {
        self.carried_turn_as(session, from, carried, None)
    }

    fn carried_turn_as(
        &self,
        session: &Session,
        from: Option<&TurnInfo>,
        carried: &Carried,
        successor: Option<String>,
    ) -> (TurnInfo, Continues) {
        let turn_id = successor.unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
        let mut now = session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let first = carried.prompt_ids.first();
        let sent = first.and_then(|p| now.sent.get(p)).cloned();
        let web = from.is_some_and(|t| t.control == Control::Web)
            || carried
                .prompt_ids
                .iter()
                .any(|p| now.sent.get(p).is_some_and(|s| s.control == Control::Web));
        // On lane reports only when every steer it carried is one.
        let reports = !carried.prompt_ids.is_empty()
            && carried
                .prompt_ids
                .iter()
                .all(|p| now.sent.get(p).is_some_and(|s| s.continues.reports));
        let asked = json!({
            "kind": super::digest::DIGEST_KIND,
            "messages": carried
                .prompt_ids
                .iter()
                .filter_map(|p| now.sent.get(p))
                .map(|s| json!({"provenance": s.continues.asked}))
                .collect::<Vec<_>>(),
        });
        now.carries.push_back((carried.seq, turn_id.clone()));
        // Who sent each line it carries, read while `steer_now` is held (below).
        let carried_devices: std::collections::HashMap<&String, Option<String>> = carried
            .prompt_ids
            .iter()
            .map(|p| (p, now.sent.get(p).and_then(|s| s.device.clone())))
            .filter(|(p, _)| now.sent.contains_key(*p))
            .collect();
        while now.carries.len() > CARRIES_KEPT {
            now.carries.pop_front();
        }
        if let Some(from) = from {
            now.successors.push_back((from.turn_id.clone(), turn_id.clone()));
            // A steer still waiting may name a turn many carries back: kept while any waits.
            if now.waiting.is_empty() {
                trim_successors(&mut now.successors);
            }
            while now.successors.len() > SUCCESSORS_MAX {
                now.successors.pop_front();
            }
        }
        drop(now);
        let from_control = from.map_or(Control::Local, |t| t.control);
        let control = match &sent {
            _ if web => Control::Web,
            Some(s) => s.control,
            None => from_control,
        };
        let (client, text, line, continues) = match sent {
            Some(s) => (s.client, s.text, s.line, s.continues),
            None => (
                from.map(|t| t.client.clone()).unwrap_or_default(),
                String::new(),
                String::new(),
                Continues::default(),
            ),
        };
        let trigger = continues.trigger || from.is_some_and(|t| t.trigger);
        let continues = Continues { reports, trigger, asked: Some(asked), ..continues };
        let prompt_id = first.cloned().unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
        let mut turn = TurnInfo::prompted(&client, &text, &turn_id, &prompt_id, control);
        turn.trigger = trigger;
        // The agent's own next turn goes on for the device that drove the one it follows, and
        // only while every line it reads is that device's too. A line `check_steer` narrowed an
        // earlier turn for, read only now, never rides into a turn the phone still owns
        // (post-merge review of cmux#43251, follow-up 1).
        turn.device = from
            .filter(|t| t.control == Control::Web && control == Control::Web)
            .and_then(|t| t.device.clone())
            .filter(|d| {
                carried.prompt_ids.iter().all(|p| {
                    carried_devices.get(p).is_some_and(|s| s.as_deref() == Some(d.as_str()))
                })
            });
        // A Local one goes on for the phone served as the app that sent a line it reads: in the
        // order it reads them, one whose Full access ended first, so it is cancelled
        // (`begin_carried`), else the first. It ends when that phone's goes off
        // (`hold_policies_again`). The person's own lines are never the phone's: the device of the
        // turn it follows only when the carry names no line it knows.
        if control == Control::Local {
            let lines: Vec<&String> = carried
                .prompt_ids
                .iter()
                .filter_map(|p| carried_devices.get(p)?.as_ref())
                .collect();
            let ended = |d: &&&String| self.phone_as_app_ended(control, Some(d.as_str())).is_some();
            turn.device = match lines.iter().find(ended).or(lines.first()) {
                Some(d) => Some((*d).clone()),
                None if carried_devices.is_empty() => {
                    from.filter(|t| t.control == Control::Local).and_then(|t| t.device.clone())
                }
                None => None,
            };
        }
        (turn.shown_as(&line), continues)
    }

    /// After `finish_turn` put `turn` in place of `from`: the turn starts, and its task runs it.
    /// One not in place (its agent was detached meanwhile) never starts.
    pub(super) fn start_carried(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        from: &str,
        next: &NextTurn,
        slot: Option<RunSlot>,
        install_turn: crate::harness_health::turns::Turn,
    ) {
        // The turn as it is now: a Web steer may have raised its control since it was put in
        // place (`check_steer`).
        let Some(mut turn) = session.turn().filter(|t| t.turn_id == next.next.turn_id) else {
            return;
        };
        turn.turn_seq = self.begin_carried(session, from, &turn, &next.carried, &next.continues);
        // The daemon stops: the next one runs it on from the log (`recover_carried`).
        if self.shutting_down() {
            return;
        }
        let (hub, session, child) = (self.clone(), session.clone(), child.clone());
        let continues = Some(next.continues.clone());
        self.scope.spawn_named(
            "carried-turn",
            Box::pin(async move {
                let _install_turn = install_turn;
                hub.run_carried(session, child, turn, continues, slot).await
            }),
        );
    }

    /// A carried turn a restart cut before its prompt went to the agent host, whose Claude Code
    /// runs it still (`hosts.rs` `recover_work`): it goes on, its prompt sent now. With `begin`
    /// (the turn before ended and named it in its `turn_result`, `carriedTo`) it starts first.
    /// The host's adapter answers that prompt at the turn's result, or at once when it owes
    /// none (`carry.rs` `adopt_carried`).
    pub(super) fn recover_carried(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        mut turn: TurnInfo,
        begin: Option<(String, Carried)>,
        continues: Continues,
        work: &super::hosts::OpenWork,
    ) {
        self.resume_before_turn();
        {
            let mut running = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if running.is_some() {
                return;
            }
            *running = Some(turn.clone());
        }
        if let Some((from, carried)) = &begin {
            let mut now =
                session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            now.carries.push_back((carried.seq, turn.turn_id.clone()));
            now.successors.push_back((from.clone(), turn.turn_id.clone()));
            drop(now);
            turn.turn_seq = self.begin_carried(session, from, &turn, carried, &continues);
        } else {
            if turn.trigger {
                self.restore_trigger_background(session, &turn.turn_id);
            }
            // Started before the restart: its cap counts from its start (`turn_cap.rs`).
            self.arm_turn_cap(session, &turn.turn_id);
        }
        if begin.is_none() {
            work.resume_interrupt(self, session, child, &turn.turn_id);
        }
        self.recovered_floor(session, turn.control, turn.device.as_deref());
        self.set_status(session, NotWaiting::Running);
        // An outage that cuts it after the restart is a cut like any other: it goes on by
        // itself (`auto_resume.rs`), once, as a turn adopted across a restart does
        // (`hosts.rs` `recover_work`). acpmux's own compactions are not continued.
        let own_compaction = turn.prompt_id.starts_with("cache-compact-")
            || turn.prompt_id.starts_with(super::cold_wake::COMPACT_ID_PREFIX);
        let continues = (!own_compaction).then_some(continues);
        let (hub, session, child) = (self.clone(), session.clone(), child.clone());
        self.scope.spawn_named(
            "recovered-carried-turn",
            Box::pin(async move {
                let _install_turn = hub.harness_turn(&session).await;
                hub.run_carried(session, child, turn, continues, None).await
            }),
        );
    }

    /// A turn a restart adopted or runs on (`hosts.rs` `recover_work`), sent by `device` as
    /// logged: a Web turn in an agent the sandbox did not start, or in a mode only a machine's
    /// Full-access setting allows (unless that machine still has it), does not go on; nor a Local
    /// one of the phone served as the app whose Full access ended (`Hub::phone_as_app_ended`).
    pub(super) fn recovered_floor(
        &self,
        session: &Session,
        control: Control,
        device: Option<&str>,
    ) {
        session.floor.mark_last_turn(control == Control::Web, device.map(str::to_owned));
        if control == Control::Web && session.floor.unsandboxed.load(Ordering::SeqCst) {
            self.remote_floor_cancel(session, "remote.unsandboxed_agent");
        }
        if self.full_access_hold(&session.meta(), control, device).is_err()
            || self.phone_as_app_ended(control, device).is_some()
        {
            self.remote_floor_cancel(session, "remote.full_access_ended");
        }
    }

    /// The carried turn's start: counted, logged as `turn_started` after `from`'s end, and its
    /// own turn cap armed (`turn_cap.rs`): the turn before's timer ends with it.
    fn begin_carried(
        self: &Arc<Self>,
        session: &Arc<Session>,
        from: &str,
        turn: &TurnInfo,
        c: &Carried,
        continues: &Continues,
    ) -> u64 {
        if !turn.trigger {
            self.clear_deferred_unread(session);
        }
        self.end_foreground_subagents(session);
        {
            let mut m = session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            m.turn_count += 1;
            if !turn.trigger {
                m.preview = Some(String::new());
            }
        }
        // A turn on lane reports only reports nothing (`lane_reports.rs`).
        self.lane_turn_on(session, continues.reports);
        self.lane_turn_asked(session, continues.asked.as_ref());
        if turn.control == Control::Web {
            session.floor.mark_last_turn(true, turn.device.clone());
        }
        let msg = json!({
            "prompt": turn.prompt_preview,
            "promptLine": turn.masked_preview,
            "client": turn.client,
            "promptId": turn.prompt_id,
            "turnId": turn.turn_id,
            "control": turn.control.as_str(),
            "trustGate": continues.trust_gate,
            "cloudMobile": session.floor.cloud_mobile_turn.load(Ordering::SeqCst),
            "trigger": turn.trigger,
            "carried": {"fromTurnId": from, "promptIds": c.prompt_ids},
            // The paired device that drove it, read back after a restart (`hosts.rs`).
            "device": self.recorded_device(turn.control, turn.device.as_deref()),
        });
        if turn.trigger {
            self.start_trigger_background(session, &turn.turn_id);
        }
        let seq = self.append(session, "mux", "turn_started", msg).seq;
        {
            let mut running = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(t) = running.as_mut().filter(|t| t.turn_id == turn.turn_id) {
                t.turn_seq = seq;
            }
        }
        self.arm_turn_cap(session, &turn.turn_id);
        self.phone_turn_ended(session, turn);
        seq
    }

    /// A Local turn of the phone served as the app that sent a line it reads, read after the turn
    /// it went into ended or adopted across a restart, runs only while that phone's Full access
    /// holds: its agent runs it already, so it is cancelled, as a prompt it queued is refused
    /// (`Hub::phone_as_app_ended`). Checked at each carry, the first and every later one.
    pub(super) fn phone_turn_ended(&self, session: &Session, turn: &TurnInfo) {
        if self.phone_as_app_ended(turn.control, turn.device.as_deref()).is_some() {
            self.remote_floor_cancel(session, "remote.full_access_ended");
        }
    }

    /// Runs carried turns until one ends with nothing carried: each holds the turn lock (its
    /// queue waited since `finish_turn` put it in place), and its prompt waits for the turn
    /// Claude Code runs now.
    async fn run_carried(
        self: Arc<Self>,
        session: Arc<Session>,
        child: Arc<ChildAgent>,
        mut turn: TurnInfo,
        // What a cut turn's continuation needs; `None` for one that is not continued (acpmux's
        // own compaction, `recover_carried`).
        mut continues: Option<Continues>,
        // The run slot the first turn held (`subsession_runs.rs`): the agent runs until the
        // last of these turns ends.
        slot: Option<RunSlot>,
    ) {
        let guard = session.turn_lock.lock().await;
        // Closes before this point were before these turns (`respawn_stopped_agent`).
        let stops = session.stops.load(Ordering::SeqCst);
        loop {
            self.hold_stalled_count(&session);
            self.set_status(&session, NotWaiting::Running);
            self.watch_silent_turn(&session, &turn.turn_id).await;
            // Debug builds only: `ACPMUX_TEST_CARRY_HOLD_MS` holds a carried turn before its
            // prompt goes out, so a test can restart the daemon there
            // (`tests/durable_agents/carried_restart.rs`). Bounded; release builds have no seam.
            #[cfg(debug_assertions)]
            if let Some(ms) =
                std::env::var("ACPMUX_TEST_CARRY_HOLD_MS").ok().and_then(|v| v.parse::<u64>().ok())
            {
                tokio::time::sleep(std::time::Duration::from_millis(ms.min(60_000))).await;
            }
            let result = match session.read_meta(|m| m.agent_session_id.clone()) {
                Some(sid) => {
                    let params =
                        json!({"sessionId": sid, "prompt": [], "_meta": {"carried": true}});
                    let on_sent = || self.watch_stalled_turn(&session, None);
                    let id = &turn.turn_id;
                    super::steer_end::agent_prompt_hook(
                        &session, &child, params, id, false, false, None, false, None, on_sent,
                    )
                    .await
                }
                None => Err(RpcError::internal("no agent session")),
            };
            let next = self.next_carried(&session, &turn.turn_id, &result);
            let (prompt_id, turn_id) = (&turn.prompt_id, &turn.turn_id);
            // As a prompt's own turn (`turns.rs`): what the agent said, and whether a model
            // switch ended the turn already.
            let agent_error = result.as_ref().err().map(|e| e.message.clone());
            let detached = session.turn().is_none_or(|t| &t.turn_id != turn_id);
            let finished = self
                .finish_turn(
                    &session,
                    &child,
                    result,
                    prompt_id,
                    turn_id,
                    turn.turn_seq,
                    None,
                    turn.trigger,
                    next.as_deref(),
                )
                .await;
            // A connection error cut the turn off: it goes on by itself (`auto_resume.rs`).
            let cut = match (&finished, &continues) {
                (Err(e), Some(c)) if !detached && next.is_none() && !turn.trigger => {
                    Some(super::auto_resume::CutTurn {
                        from: c.from.as_deref(),
                        prompt_id,
                        turn_id,
                        control: turn.control,
                        device: turn.device.as_deref().filter(|_| turn.control == Control::Local),
                        trust_gate: c.trust_gate,
                        not_before: super::auto_resume::reset_hint::error_reset_at(
                            e.data.as_ref(),
                            super::now_ms(),
                        ),
                        error: super::turn_errors::continuation_error(
                            agent_error.as_deref(),
                            &e.message,
                        ),
                        slash: None,
                    })
                }
                _ => None,
            };
            self.schedule_auto_resume(&session, turn_id, cut);
            // A Stop that ended the agent of this turn starts it again now, as a prompt's turn
            // does (`cancel.rs`), with the turn lock still held.
            self.respawn_stopped_agent(&session, turn_id, stops).await;
            let Some(next) = next else { break };
            let NextTurn { carried, next: next_turn, continues: next_continues } = *next;
            // As it is now (`start_carried`).
            let Some(mut next_turn) = session.turn().filter(|t| t.turn_id == next_turn.turn_id)
            else {
                break;
            };
            next_turn.turn_seq =
                self.begin_carried(&session, turn_id, &next_turn, &carried, &next_continues);
            continues = Some(next_continues);
            turn = next_turn;
            // The daemon stops: the next one runs this turn on from the log (`recover_carried`).
            if self.shutting_down() {
                break;
            }
        }
        // A route switch asked during these turns must wait for the full quiet gate. The turn
        // guard is still held here, so the idle reaper or the next prompt owns the census and
        // hibernation instead of cutting descendants at the turn boundary (`route_switch.rs`).
        if session.route_switch.load(Ordering::SeqCst) {
            self.respawn_when_quiet_required(&session);
        }
        // Freed while the turn lock is held, as a turn's guard frees it (`TurnGuard`).
        drop(slot);
        drop(guard);
    }

    /// The session's turn if it is `turn` or a turn carried on from it (`carried_turn`), else
    /// `None`: a Stop that saw `turn` stops what its agent runs now (`cancel.rs`).
    pub(super) fn carried_on(session: &Session, turn: &TurnInfo) -> Option<TurnInfo> {
        session.turn().filter(|current| Self::succeeds(session, &turn.turn_id, &current.turn_id))
    }

    /// Whether turn `to` is turn `from` or a turn carried on from it (`carried_turn`).
    pub(super) fn succeeds(session: &Session, from: &str, to: &str) -> bool {
        let now = session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut id = from;
        // Each step moves to a newer entry, so this ends within the kept entries.
        for _ in 0..=now.successors.len() {
            if id == to {
                return true;
            }
            match now.successors.iter().find(|(f, _)| f == id) {
                Some((_, next)) => id = next,
                None => return false,
            }
        }
        false
    }

    /// The turn a steer read in carry `seq`'s turn went into, once the turn before named it
    /// (`carried_turn`): `None` past [`CARRIED_WAIT`].
    pub(super) async fn carried_into(session: &Session, seq: u64) -> Option<String> {
        let deadline = tokio::time::Instant::now() + CARRIED_WAIT;
        loop {
            // Notified by `finish_turn` as it puts the next turn in place, after it was named.
            let moved = session.queue_moved.notified();
            tokio::pin!(moved);
            moved.as_mut().enable();
            let into = {
                let now =
                    session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                now.carries.iter().rev().find(|(s, _)| *s == seq).map(|(_, t)| t.clone())
            };
            if into.is_some() {
                return into;
            }
            if tokio::time::timeout_at(deadline, moved).await.is_err() {
                return None;
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "carried_turn_tests.rs"]
mod tests;
