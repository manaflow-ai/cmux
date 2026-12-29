//! Harness failures and command-sandbox projection types (`acpmux::session_liveness`).

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const FAILED_ATTEMPTS: u32 = 3;
/// At most this many turn results are read back to rebuild a projection an older daemon
/// never saved: a long run of failures costs one bounded read, and the rebuilt one is saved.
pub const RESTORE_RESULTS: usize = 32;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HarnessFailures {
    pub through_seq: u64,
    attempts: u32,
    since: u64,
    reason: Option<StuckReason>,
    error: String,
    /// Turn results whose agent process never answered: it exited or failed to spawn
    /// (`agent.exited`, `spawn.failed`), or the prompt never reached one (`agentStarted: false`),
    /// counted since this field was saved. Never reset.
    #[serde(skip_serializing_if = "is_zero")]
    no_agent_turns: u64,
    /// Whether any turn result since this field was saved shows the agent ran (any other
    /// outcome). Never reset: one such turn may have called its model.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    agent_ran: bool,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// Its harness's own command sandbox (`hub/harness_sandbox.rs`), projected from the mux
/// `harness_sandbox_failed` and `harness_sandbox_recovered` records and saved with the session,
/// so a restart keeps it: when it first refused a command, kept for good, and whether it
/// refuses them now.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HarnessSandbox {
    pub first_at: Option<u64>,
    pub failing: bool,
    pub error: Option<String>,
    pub remote: bool,
}

impl HarnessSandbox {
    pub const FAILED: &str = "harness_sandbox_failed";
    pub const RECOVERED: &str = "harness_sandbox_recovered";

    pub fn is_none(&self) -> bool {
        self == &Self::default()
    }

    /// A mux record of `kind` appended at `at`, redacting any error text through `redact`;
    /// every other kind changes nothing.
    pub fn observe_with(
        &mut self,
        kind: &str,
        msg: &Value,
        at: u64,
        redact: impl FnOnce(&str) -> String,
    ) {
        let first = msg.get("firstAt").and_then(Value::as_u64);
        match kind {
            Self::FAILED => {
                self.first_at = self.first_at.or(first).or(Some(at));
                self.failing = true;
                self.error = msg.get("error").and_then(Value::as_str).map(redact);
                self.remote = msg.get("remote").and_then(Value::as_bool).unwrap_or(false);
            }
            Self::RECOVERED => {
                self.first_at = self.first_at.or(first);
                self.failing = false;
                self.error = None;
                self.remote = false;
            }
            _ => {}
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(any(test, feature = "schema"), derive(schemars::JsonSchema))]
#[serde(rename_all = "snake_case")]
pub enum StuckReason {
    HarnessUnavailable,
    Capacity,
    Auth,
    SpawnFailed,
}

impl HarnessFailures {
    /// No failures, with every record through `seq` already accounted for.
    pub fn after(seq: u64) -> Self {
        Self { through_seq: seq, ..Self::default() }
    }

    pub fn observe_with(
        &mut self,
        result: &Value,
        seq: u64,
        at: u64,
        is_no_agent_kind: impl FnOnce(&str) -> bool,
        classify: impl FnOnce(&Value, &str) -> Option<StuckReason>,
        redact: impl FnOnce(&str) -> String,
    ) {
        if seq <= self.through_seq {
            return;
        }
        self.through_seq = seq;
        let status = result["status"].as_str().unwrap_or_default();
        let kind = result["errorKind"].as_str().unwrap_or_default();
        // A turn whose prompt never reached an agent (`fail_unstarted_turn` writes
        // `agentStarted: false`: a remote start refused, a host that did not answer) is one too,
        // typed or not; its kind stays what it was, so `classify` reads it as before.
        if status == "failed" && (is_no_agent_kind(kind) || result["agentStarted"] == false) {
            self.no_agent_turns = self.no_agent_turns.saturating_add(1);
        } else {
            self.agent_ran = true;
        }
        let kept = (self.no_agent_turns, self.agent_ran);
        let reset = |seq| Self {
            through_seq: seq,
            no_agent_turns: kept.0,
            agent_ran: kept.1,
            ..Self::default()
        };
        if status == "completed" && result["stopReason"] != "cancelled" {
            *self = reset(seq);
            return;
        }
        let error = result["errorText"].as_str().or_else(|| result["error"].as_str()).unwrap_or("");
        let reason = (status == "failed").then(|| classify(result, error)).flatten();
        if let Some(reason) = reason {
            self.attempts = self.attempts.saturating_add(1);
            if self.attempts == FAILED_ATTEMPTS {
                self.since = at;
            }
            self.reason = Some(reason);
            // Scan before truncation so cutting a credential cannot hide its shape.
            self.error = redact(error);
        } else if self.attempts < FAILED_ATTEMPTS {
            // A different failure or cancellation breaks a not-yet-stuck streak.
            // Once stuck, only a successful turn proves recovery.
            *self = reset(seq);
        }
    }

    /// No failures through `seq`, as when its agent shows work: it ran, whatever its turns'
    /// results said ([`Self::agent_never_ran`] is false from here on).
    pub fn ran_after(&self, seq: u64) -> Self {
        Self {
            through_seq: seq,
            no_agent_turns: self.no_agent_turns,
            agent_ran: true,
            ..Self::default()
        }
    }

    /// Whether every one of the chat's `turns` ended with its agent process failing to run, with
    /// none showing the agent ran: a chat that has never worked, so the user's own reply is still
    /// there to try again once the harness is up.
    pub fn agent_never_ran(&self, turns: u64) -> bool {
        !self.agent_ran && self.no_agent_turns > 0 && self.no_agent_turns >= turns
    }

    /// Why this chat is stuck, when it became stuck, and the latest error, once three consecutive
    /// failures have happened.
    pub fn stuck(&self) -> Option<(StuckReason, u64, &str)> {
        (self.attempts >= FAILED_ATTEMPTS).then(|| {
            (
                self.reason.unwrap_or(StuckReason::HarnessUnavailable),
                self.since,
                self.error.as_str(),
            )
        })
    }
}
