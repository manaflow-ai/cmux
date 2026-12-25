//! Usage-limit pause: when a Chief turn fails because its harness account hit
//! a usage limit (`auto_resume::StopKind::UsageLimit`), the host pauses at
//! once instead of letting automations, sleep wakes, check-ins, subagent
//! reports, watches, or retry ledgers fire doomed turns into the same limit.
//!
//! The pause persists in `HostState::usage_limit_hold`, so a restart keeps it.
//! It ends when:
//! - the Chief's configured turn harness changes to another harness (via
//!   `chief.engine.set` or `engine.json`), or
//! - the owner explicitly sends a message or clicks Retry / Continue (trying
//!   one turn on the current harness; if the limit still holds, that turn
//!   re-enters the pause immediately).

use serde_json::json;

use super::{Brain, Queued, Source, now_ms};
use crate::harness_gate::Admitted;
use crate::state::UsageLimitHold;

/// Appended to the turn-failure message when the host enters a usage-limit pause.
pub(super) const PAUSED_NOTICE: &str =
    "Chief is paused until you switch engines or send a message.";

impl Brain {
    /// Whether the Chief is paused because its turn harness hit a usage limit.
    pub fn usage_limit_hold(&self) -> Option<&UsageLimitHold> {
        self.state.usage_limit_hold.as_ref()
    }

    pub(super) fn usage_limit_held(&self) -> bool {
        self.state.usage_limit_hold.is_some()
    }

    /// Whether `harness` matches the exhausted harness or fallback profile of
    /// an active usage-limit pause.
    pub(super) fn usage_limit_held_harness(&self, harness: &str) -> bool {
        self.state
            .usage_limit_hold
            .as_ref()
            .is_some_and(|hold| hold.harness == harness || hold.profile.as_deref() == Some(harness))
    }

    /// The effective harness the next turn would run on (including any active
    /// `brain_stand_in` fallback).
    fn effective_next_harness(&mut self) -> String {
        let (mut engine, _, _) = self.next_engine();
        let _ = self.brain_stand_in(&mut engine);
        engine.harness
    }

    /// Inspects a non-quiet, non-tool-stopped turn failure: if the error is an
    /// account usage limit on the harness the Chief's next turn still uses,
    /// enters the durable pause and returns true.
    pub(super) fn maybe_start_usage_limit_hold(
        &mut self,
        error: Option<&str>,
        used_harness: Option<&Admitted>,
    ) -> bool {
        let Some(error) = error.map(crate::turn::error_head) else {
            return false;
        };
        let crate::auto_resume::StopKind::UsageLimit(reason) =
            crate::auto_resume::classify_error(error)
        else {
            return false;
        };
        let configured = self
            .turn_engine
            .as_ref()
            .map(|e| e.harness.as_str())
            .unwrap_or(self.settings.harness.as_str())
            .to_owned();
        let profile = used_harness
            .map(|h| h.profile.as_str())
            .filter(|p| !p.is_empty() && *p != configured.as_str())
            .map(str::to_owned);
        let requested = used_harness
            .map(|h| h.requested.as_str())
            .filter(|r| !r.is_empty());
        let next = self.effective_next_harness();
        let still_same = next == configured
            || profile.as_deref() == Some(next.as_str())
            || requested == Some(next.as_str());
        if !still_same {
            return false;
        }
        let hold = UsageLimitHold {
            harness: configured,
            profile,
            reason,
            since_ms: now_ms(),
            handled_seq: self.handled,
        };
        let display_harness = hold
            .profile
            .as_deref()
            .unwrap_or(hold.harness.as_str())
            .to_owned();
        let reason_log = hold.reason.clone();
        self.state.usage_limit_hold = Some(hold.clone());
        self.usage_limit_hold_arrival = self.last_arrival;
        // Disarm pending model-turn ledger timers so neither ledger fires doomed
        // turns while paused; zero-LLM host-posted outcomes (`!requires_chief`)
        // stay armed so the person still sees finished subagent results.
        for a in &mut self.state.awaiting {
            a.due_ms = None;
        }
        for u in &mut self.state.untold {
            if u.requires_chief {
                u.due_ms = None;
            }
        }
        // Drop already-queued retry nags; real work (subagent reports, watches,
        // messages) stays queued until the pause ends.
        self.queue.retain(|q| {
            !matches!(q.source, Source::ReplyCheck { .. })
                && !(matches!(q.source, Source::Note)
                    && (q.text.starts_with(super::UNTOLD_TAG)
                        || super::spawn_text::no_text_ids(&q.text).is_some()))
        });
        self.save();
        self.trace.emit(
            "usage_limit.paused",
            json!({
                "harness": hold.harness,
                "profile": hold.profile,
                "reason": hold.reason,
            }),
        );
        // WARN: the error journal (`cmux errors`) harvests host.log lines by level word.
        (self.log)(&format!(
            "WARN Chief paused immediately after {display_harness} hit a usage limit: {reason_log}"
        ));
        true
    }

    /// Clears the usage-limit pause if the Chief's configured turn harness now
    /// differs from the exhausted harness. Returns true when a pause ended.
    pub(super) fn clear_usage_limit_hold_if_engine_changed(&mut self) -> bool {
        let Some((held_harness, held_profile)) = self
            .state
            .usage_limit_hold
            .as_ref()
            .map(|h| (h.harness.clone(), h.profile.clone()))
        else {
            return false;
        };
        let next = self.effective_next_harness();
        if next == held_harness || held_profile.as_deref() == Some(next.as_str()) {
            return false;
        }
        self.clear_usage_limit_hold(&format!("engine switched from {held_harness} to {next}"));
        true
    }

    /// Clears the usage-limit pause, advances overdue cron schedules so
    /// resuming never burst-fires stale schedules, and re-arms disarmed reply
    /// and outcome ledger checks.
    pub(super) fn clear_usage_limit_hold(&mut self, why: &str) {
        let Some(hold) = self.state.usage_limit_hold.take() else {
            return;
        };
        self.reschedule_overdue_automations((self.clock)());
        self.rearm_reply_checks();
        self.schedule_outcome_checks();
        self.save();
        self.trace.emit(
            "usage_limit.resumed",
            json!({
                "harness": hold.harness,
                "profile": hold.profile,
                "why": why,
            }),
        );
        (self.log)(&format!("usage-limit pause ended ({why})"));
    }

    /// Whether `item` is an explicit owner turn queued after the pause began
    /// (a new owner message or Retry / Continue action).
    pub(super) fn owner_resumes_usage_limit(&self, item: &Queued) -> bool {
        if item.arrival <= self.usage_limit_hold_arrival {
            return false;
        }
        if matches!(item.source, Source::OwnerAction { .. }) {
            return true;
        }
        if !item.is_owner_message() {
            return false;
        }
        if item.conversation.is_none()
            && let Source::Message { seq, .. } = item.source
            && let Some(hold) = self.state.usage_limit_hold.as_ref()
            && hold.handled_seq > 0
            && seq <= hold.handled_seq
        {
            return false;
        }
        true
    }

    /// Moves all queued items for `conversation` ahead of other conversations
    /// (preserving relative order) so an owner resume turn runs the owner's
    /// conversation first rather than a held item from another chat.
    pub(super) fn prioritize_conversation(&mut self, conversation: Option<&str>) {
        let (matching, rest): (Vec<Queued>, Vec<Queued>) = self
            .queue
            .drain(..)
            .partition(|q| q.conversation.as_deref() == conversation);
        self.queue.extend(matching);
        self.queue.extend(rest);
    }
}
