//! What asked for the person's attention (hq#1920): how long permission
//! questions waited for an answer, and how often an account hit its limit.
//! Part of one session's fold (`super::SessionFold`).

use crate::store::EventRecord;
use serde_json::Value;
use std::collections::HashMap;

struct OpenQuestion {
    asked_at: u64,
    automatic: bool,
}

#[derive(Default)]
pub(super) struct Attention {
    /// Questions asked in the range and not answered yet, by permission id,
    /// with when they were asked.
    open: HashMap<String, OpenQuestion>,
    /// Asked in the range without an id, or under an id asked again: never
    /// matched to an answer.
    unmatched: u64,
    pub answered: u64,
    pub wait_ms: u64,
    pub wait_max_ms: u64,
    pub wait_samples: Vec<u64>,
    pub limit_errors: u64,
}

impl Attention {
    /// One `dir: mux` record at `at`; `in_range` says whether `at` is in
    /// the requested range.
    pub fn record(&mut self, record: &EventRecord, in_range: bool) {
        let id = || record.msg.get("permissionId").and_then(Value::as_str);
        match record.kind.as_str() {
            "permission_request" if in_range => match id() {
                // An id asked twice: the earlier ask is never answered.
                Some(id) => {
                    let question = OpenQuestion { asked_at: record.at, automatic: false };
                    if self.open.insert(id.to_owned(), question).is_some() {
                        self.unmatched += 1;
                    }
                }
                None => self.unmatched += 1,
            },
            // A policy switch can answer a question that was already on screen.
            "permission_auto" if in_range => {
                if record.msg.get("cancelled").and_then(Value::as_bool) == Some(true) {
                    return;
                }
                if let Some(question) = id().and_then(|id| self.open.get_mut(id))
                    && !question.automatic
                {
                    question.automatic = true;
                    self.answered += 1;
                }
            }
            // A reissued question keeps its id: the wait runs from the first
            // ask. A decision after the range leaves it open as of the range.
            "permission_decision" if in_range => {
                if let Some(question) = id().and_then(|id| self.open.remove(id)) {
                    let wait = record.at.saturating_sub(question.asked_at);
                    if !question.automatic {
                        self.answered += 1;
                    }
                    self.wait_ms += wait;
                    self.wait_max_ms = self.wait_max_ms.max(wait);
                    if !question.automatic {
                        self.wait_samples.push(wait);
                    }
                }
            }
            // Every failed turn writes `turn_error` (older logs only it), so
            // it counts the turn once; a failover is a limit the fallback
            // carried the turn past.
            "turn_error" if in_range => self.limit_hit(record.msg.get("error")),
            "failover" if in_range => self.limit_hit(record.msg.get("reason")),
            _ => {}
        }
    }

    fn limit_hit(&mut self, message: Option<&Value>) {
        if message.and_then(Value::as_str).is_some_and(crate::hub::is_limit_error) {
            self.limit_errors += 1;
        }
    }

    /// Questions asked in the range with no answer in it: still open, or
    /// lost when the daemon that asked died. Automatic answers may remain
    /// open until their bookkeeping decision arrives, but are not unanswered.
    pub fn unanswered(&self) -> u64 {
        self.open.values().filter(|question| !question.automatic).count() as u64 + self.unmatched
    }
}

/// Estimated agent wait avoided by automatic answers in the same range.
pub(super) fn estimated_wait_avoided(waits: &mut [u64], auto_answers: u64) -> Option<u64> {
    if waits.is_empty() || auto_answers == 0 {
        return None;
    }
    let even = waits.len() % 2 == 0;
    let (lower, upper_middle, _) = waits.select_nth_unstable(waits.len() / 2);
    let median = if even { upper_middle.midpoint(*lower.iter().max()?) } else { *upper_middle };
    Some(median.saturating_mul(auto_answers))
}
