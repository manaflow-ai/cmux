//! The outcome ledger: every finished subagent's outcome reaches the person
//! in Chief's own words (never host-posted pills or raw `aN` notices).
//!
//! A subagent joins `HostState::untold` when its final report is delivered
//! (not one the person stopped, and not exhausted retryable-error noise) and
//! leaves when a Chief post names it (by its workspace/tab link, workspace
//! title, or fallback id). A turn that saw the report and ended without naming
//! it leaves a check; when it is due and no turn runs, one retry turn starts
//! on an `[untold]` note so Chief tells the person in its own words. A Chief
//! that still says nothing gets no loop. A subagent Chief sends back to work
//! (tell, restart, resume) leaves too: its next report is the one to tell.

use std::time::{Duration, Instant};

use cmux_conversation::{Op, Part};
use optchat_core::Kind;

use super::{Brain, Phase, Source, now_ms};
use crate::state::{SubStatus, Untold};

/// The first word of an outcome retry turn's note.
pub const UNTOLD_TAG: &str = "[untold]";

/// Legacy idempotency prefixes for host-authored chat messages. The host no
/// longer sends these, but keeps the prefixes so in-flight outbox entries from
/// an older host still settle or fall back to Chief cleanly on upgrade.
pub const HOST_OUTCOME_KEY: &str = "host-outcome:";
pub const HOST_SPAWN_KEY: &str = "host-spawn:";

/// The wait after the turn that saw a report ended, before the check: a
/// batching window, so subagents that finish close together are told in one
/// digest turn, not one forced turn each (Leo, 2026-11-02: 22 `[untold]`
/// turns in four days, one per report). Each later turn end moves every
/// pending check to its own window, up to [`UNTOLD_MAX_HOLD`] after the
/// subagent finished.
pub const UNTOLD_WAIT: Duration = Duration::from_secs(120);

/// The longest an outcome waits for its batch, from when it finished.
pub const UNTOLD_MAX_HOLD: Duration = Duration::from_secs(600);

/// Retry turns per subagent before it is dropped.
pub const MAX_UNTOLD_TRIES: u32 = 1;

impl Brain {
    /// The finished subagents whose outcome no Chief post told yet.
    pub fn untold_outcomes(&self) -> Vec<String> {
        self.state.untold.iter().map(|u| u.id.clone()).collect()
    }

    /// Subagent `id`'s final report was delivered: its outcome waits to be told
    /// by Chief (unless it is retryable-error auto-resume noise).
    pub(super) fn note_finished(&mut self, id: &str, report: &str, _policy: Option<&str>) {
        if crate::auto_resume::is_auto_resume_noise(report) {
            return;
        }
        if self.state.untold.iter().any(|u| u.id == id) {
            return;
        }
        self.state.untold.push(Untold {
            id: id.to_owned(),
            since_ms: now_ms(),
            requires_chief: true,
            ..Untold::default()
        });
        self.save();
    }

    /// Chief sent subagent `id` back to work (a tell, restart or resume): it
    /// runs again, and its next report is the one to tell, so this one asks
    /// for no post (persona replay, Oct 28: "this ping is noise").
    pub(super) fn outcome_resumed(&mut self, id: &str) {
        // Nor does the running turn owe it now (landed_told.rs).
        self.turn_landed.retain(|(i, _)| i != id);
        let reopened = self.state.sub(id).is_some_and(|(_, sub)| sub.reopened);
        if let Some(sub) = self.state.sub_mut(id) {
            sub.reopened = false;
        }
        let before = self.state.untold.len();
        self.state.untold.retain(|u| u.id != id);
        if reopened || self.state.untold.len() != before {
            self.save();
        }
    }

    /// The owner took Chief post `op`: every subagent it names (by workspace
    /// or tab link, workspace title, or fallback id) is told.
    pub(super) fn outcome_posted(&mut self, op: &Op) {
        let Op::MessageSend { parts, .. } = op else {
            return;
        };
        let text: String = parts
            .iter()
            .filter_map(|p| match p {
                Part::Text { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        let host_outcomes: Vec<String> = self
            .state
            .untold
            .iter()
            .filter(|u| u.posted_key.as_deref() == Some(client_key(op)))
            .map(|u| u.id.clone())
            .collect();
        let host_spawn = client_key(op).starts_with(HOST_SPAWN_KEY);
        // Every open subagent it names was told now (`<open-items>`).
        let mentioned_ids: Vec<String> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|sub| {
                let open = sub.at_work()
                    || sub.waiting()
                    || matches!(sub.status, SubStatus::Done | SubStatus::Reported);
                open && self.sub_mentioned_in(&text, sub)
            })
            .map(|sub| sub.id.clone())
            .collect();
        let now = self.now();
        let mut told = false;
        for id in &mentioned_ids {
            if let Some(sub) = self.state.sub_mut(id) {
                sub.told_ms = now;
                told = true;
            }
        }
        let host_spawn_note =
            host_spawn.then_some("host posted the subagent start; it is in the Chief log");
        if self.state.untold.is_empty() {
            if told {
                self.save();
            }
            if let Some(note) = host_spawn_note
                && let Err(e) = self.chat.append(Kind::Note, note)
            {
                (self.log)(&format!("logging host subagent start failed: {e}"));
            }
            return;
        }
        let before = self.state.untold.len();
        self.state.untold.retain(|u| {
            !host_outcomes.contains(&u.id)
                && !mentioned_ids.contains(&u.id)
                && !names(&text, &u.id)
        });
        if self.state.untold.len() != before {
            for id in host_outcomes {
                let note = format!("host posted subagent {id}'s result; it is in the Chief log");
                if let Err(e) = self.chat.append(Kind::Note, &note) {
                    (self.log)(&format!("logging host outcome {id} failed: {e}"));
                }
            }
            if let Some(note) = host_spawn_note
                && let Err(e) = self.chat.append(Kind::Note, note)
            {
                (self.log)(&format!("logging host subagent start failed: {e}"));
            }
            self.save();
        }
    }

    /// Whether subagent `id`'s report still waits in the queue, unseen.
    fn report_queued(&self, id: &str) -> bool {
        self.queue
            .iter()
            .any(|q| matches!(&q.source, Source::Spawn(r) if r.subs.iter().any(|(s, _)| s == id)))
    }

    /// A turn ended: each untold subagent whose report it saw gets a check,
    /// and every pending check moves to the same batching window.
    pub(super) fn schedule_outcome_checks(&mut self) {
        // Under the loop guard no check is due: the person's next turn
        // carries the outcomes (budget_hold.rs).
        if self.state.untold.is_empty() || self.budget_held() {
            return;
        }
        let now = now_ms();
        let seen: Vec<bool> = self
            .state
            .untold
            .iter()
            .map(|u| !self.report_queued(&u.id))
            .collect();
        for (u, seen) in self.state.untold.iter_mut().zip(seen) {
            if seen || u.due_ms.is_some() {
                u.due_ms = Some(batched_due(u.since_ms, now));
            }
        }
        self.save();
    }

    /// When the next outcome check is due, on the brain's clock.
    pub(super) fn next_outcome_due(&self) -> Option<Instant> {
        let at = self.state.untold.iter().filter_map(|u| u.due_ms).min()?;
        Some(Instant::now() + Duration::from_millis(at.saturating_sub(now_ms())))
    }

    /// Runs every outcome check due at `now` (ms since the epoch): a running
    /// turn moves it later; else one retry turn asks Chief to tell the person
    /// in its own words (never host-posting pills), and those already retried
    /// are dropped.
    pub fn fire_outcome_checks_at(&mut self, now: u64) {
        if !self
            .state
            .untold
            .iter()
            .any(|u| u.due_ms.is_some_and(|d| d <= now))
        {
            return;
        }
        // The loop guard refuses every send: a retry turn could post nothing.
        // The outcomes wait, kept and not retried, for the person's next
        // message, whose turn names them (budget_hold.rs).
        if self.budget_held() {
            for u in self.state.untold.iter_mut() {
                if u.due_ms.is_some_and(|d| d <= now) {
                    u.due_ms = None;
                }
            }
            self.save();
            (self.log)("outcome checks wait: the loop guard refuses the Chief's messages");
            return;
        }
        if self.phase != Phase::Idle || self.resume_at.is_some() {
            let later = now + UNTOLD_WAIT.as_millis() as u64;
            for u in self.state.untold.iter_mut() {
                if u.due_ms.is_some_and(|d| d <= now) {
                    u.due_ms = Some(later);
                }
            }
            self.save();
            return;
        }
        let mut retry: Vec<String> = Vec::new();
        let mut dropped: Vec<String> = Vec::new();
        for u in self.state.untold.iter_mut() {
            if u.due_ms.is_none_or(|d| d > now) {
                continue;
            }
            if u.posted_key.is_some() {
                continue;
            }
            if u.tries >= MAX_UNTOLD_TRIES {
                dropped.push(u.id.clone());
                continue;
            }
            u.tries += 1;
            // Checked again once the retry turn ends.
            u.due_ms = None;
            retry.push(u.id.clone());
        }
        self.state.untold.retain(|u| !dropped.contains(&u.id));
        if !dropped.is_empty() {
            (self.log)(&format!(
                "outcome never told after a retry: {}",
                dropped.join(", ")
            ));
        }
        if !retry.is_empty() {
            (self.log)(&format!(
                "outcome not told yet: {}; starting a retry turn",
                retry.join(", ")
            ));
            let labels: Vec<String> = retry.iter().map(|id| self.sub_display_label(id)).collect();
            self.queue
                .retain(|q| !(matches!(q.source, Source::Note) && q.text.starts_with(UNTOLD_TAG)));
            self.save();
            self.queue(untold_note(&labels), Source::Note);
        } else {
            self.save();
        }
    }

    /// A legacy host-authored outcome post was refused. Keep the report and
    /// wake the Chief so it can tell the person in its own words.
    pub(super) fn host_post_refused(&mut self, key: &str) -> bool {
        let Some(named) = key.strip_prefix(HOST_OUTCOME_KEY) else {
            return false;
        };
        let named: Vec<&str> = named.split(',').map(report_id).collect();
        let held = self.state.budget_hold;
        let mut ids = Vec::new();
        for u in self.state.untold.iter_mut() {
            if !named.contains(&u.id.as_str()) {
                continue;
            }
            u.posted_key = None;
            u.requires_chief = true;
            u.due_ms = (!held).then(now_ms);
            ids.push(u.id.clone());
        }
        if ids.is_empty() {
            return false;
        }
        self.save();
        if !held {
            let labels: Vec<String> = ids.iter().map(|id| self.sub_display_label(id)).collect();
            self.queue(untold_note(&labels), Source::Note);
        }
        true
    }

    /// A legacy host-authored spawn post was refused. Queue a `[no text]` note
    /// so Chief writes the words itself.
    pub(super) fn host_spawn_refused(&mut self, key: &str) -> bool {
        let Some(ids) = key.strip_prefix(HOST_SPAWN_KEY) else {
            return false;
        };
        let ids: Vec<String> = ids.split(',').map(str::to_owned).collect();
        if ids.is_empty() || ids.iter().any(String::is_empty) {
            return false;
        }
        if self.budget_held() {
            self.hold_spawns(ids);
        } else {
            let labels: Vec<String> = ids.iter().map(|id| self.sub_display_label(id)).collect();
            for id in ids {
                if !self.queued_no_text_spawns.contains(&id) {
                    self.queued_no_text_spawns.push(id);
                }
            }
            self.queue(
                crate::brain::spawn_text::no_text_note(&labels),
                Source::Note,
            );
        }
        true
    }
}

/// The subagent of a legacy host outcome key part (`a12@1796…`, or a bare `a12`).
fn report_id(part: &str) -> &str {
    part.split_once('@').map_or(part, |(id, _)| id)
}

fn client_key(op: &Op) -> &str {
    match op {
        Op::MessageSend { client_msg_id, .. } => client_msg_id,
        _ => "",
    }
}

/// Whether `text` names subagent `id` as a word (`a1` is not in `a12`).
pub(super) fn names(text: &str, id: &str) -> bool {
    let word = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
    text.match_indices(id).any(|(at, _)| {
        !word(text[..at].chars().next_back()) && !word(text[at + id.len()..].chars().next())
    })
}

/// When the check of an outcome that finished at `since_ms` is due, for a
/// turn that ended at `now`: one window later, but no later than
/// [`UNTOLD_MAX_HOLD`] after it finished (and never before `now`).
pub fn batched_due(since_ms: u64, now: u64) -> u64 {
    let window = now + UNTOLD_WAIT.as_millis() as u64;
    let cap = since_ms.saturating_add(UNTOLD_MAX_HOLD.as_millis() as u64);
    window.min(cap).max(now)
}

/// The retry turn's note.
fn untold_note(labels: &[String]) -> String {
    format!(
        "{UNTOLD_TAG} These tasks finished and the person has not been told their outcome: {}.\n\
         Tell the person now in one message, one line each, naming each task by its workspace or \
         tab title linked as [title](cmux://workspace/ws_…) or [title](cmux://tab/tab_…) (never \
         by an agent id like a12): what changed, what is still open, and what you do about it \
         (follow up, restart, or done). If one needs nothing from them, still say its result in \
         that one line.",
        labels.join(", ")
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_check_waits_one_window_capped_by_the_max_hold() {
        let w = UNTOLD_WAIT.as_millis() as u64;
        let hold = UNTOLD_MAX_HOLD.as_millis() as u64;
        assert_eq!(batched_due(1_000, 1_000), 1_000 + w);
        // A later turn end moves it, but not past the hold.
        assert_eq!(batched_due(1_000, 1_000 + hold - 10), 1_000 + hold);
        // Past the hold already: due now.
        assert_eq!(batched_due(1_000, 1_000 + hold + 5), 1_000 + hold + 5);
    }

    #[test]
    fn legacy_report_id_parses_both_key_shapes() {
        assert_eq!(report_id("a1379@7"), "a1379");
        assert_eq!(report_id("a1379"), "a1379", "an older host's key");
    }
}
