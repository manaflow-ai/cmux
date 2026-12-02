//! What the updater last did, as the machine's Cloud status report carries
//! it (`updater`), so the Cloud's census can read why a build reached its
//! first machine when it did instead of guessing (cmux-platform Census.ts
//! `UpdaterLook`).
//!
//! The block holds fixed codes, commit IDs and times (Unix ms) only. No session name and
//! no error text leaves the machine: a busy check's reason is the kind of
//! thing that held it, never the names.
//!
//! - `outcome`, `reason` and `at` describe the last check: `current`,
//!   `older`, `rolled-back-before`, `held` (reason `connect-hold`), `busy`
//!   (reasons `turn`, `carrier`, `unread`, joined by `+`), `swapped`, `off`
//!   or `failed` (reason: the step it stopped at, [`failed_step`]).
//! - `offered_commit`, `seen_at` and `waited` describe the last update run:
//!   the offered build, when it first appeared, and the run's last wait
//!   (`held:<reason>` or `busy:<reason>`). A new offer starts a fresh run.
//! - `swapped` is the last flip: the build's commit (12 characters) and when,
//!   and once the new build served, `turns_lost`: how many sessions mid-turn
//!   at the flip's restarts its acpmux did not keep (0 is the goal; absent:
//!   not counted, as on a build from before the field).
//!
//! The check writes the block into the updater's state ([`super::State`]).
//! [`report`] reads it, and also [`super::PENDING_FILE`]. The flip's own
//! check may not live to save its outcome, because the restart it queues
//! ends the process. The pending file, written before the flip, still names
//! the swap.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config::Paths;

/// The image's one pre-ready check, retained across exec and later updater checks.
/// Versions are content-addressed cmux-tui binaries (SHA256), not profile numbers.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FirstReady {
    pub image_behind: Option<bool>,
    pub from_version: Option<String>,
    pub to_version: Option<String>,
    pub channel_commit: Option<String>,
    pub started_at: u64,
    pub finished_at: u64,
    pub check_ms: u64,
    pub update_ms: Option<u64>,
    pub outcome: String,
    /// Why an `on_image` step left the image's build, as a [`failed_step`] code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// The updater's last check and its last update run.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Look {
    pub outcome: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offered_commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen_at: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waited: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swapped: Option<Swap>,
    /// How the last flip ended: its new build proved itself (`updated`) or
    /// was flipped back (`rolled_back`). Kept across later checks, so the
    /// census can tell a build that stayed from one that never did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settled: Option<Settled>,
}

/// One flip: the build's commit (its first 12 characters) and when (Unix ms).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Swap {
    pub commit: String,
    pub at: u64,
    /// The turns the flip's restarts cut ([`super::turns_lost_in`]), once the new
    /// build served; None until then, or when they could not be counted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turns_lost: Option<u32>,
}

/// How a flip ended: the build's commit (its first 12 characters), `updated`
/// or `rolled_back`, and when (Unix ms).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settled {
    pub commit: String,
    pub outcome: String,
    pub at: u64,
}

/// A flip's end, as [`Settled::outcome`] names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Settle {
    Updated,
    RolledBack,
}

/// One check's outcome as codes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Seen {
    Current,
    Older,
    RolledBackBefore,
    /// A hold the check honors stopped the flip (its reason code).
    Held(String),
    /// Sessions or a look that could not read held it (its reason code).
    Busy(String),
    /// The flip to this commit happened.
    Swapped(String),
    Off,
    /// The check failed at this step ([`failed_step`]).
    Failed(&'static str),
}

/// A commit as the Cloud's census names a build: its first 12 characters.
fn short(commit: &str) -> String {
    commit.chars().take(12).collect()
}

impl Look {
    /// `prev` after one check that found `seen` at `at` (Unix ms).
    pub fn next(prev: Option<Look>, seen: Seen, at: u64, offered_commit: Option<&str>) -> Look {
        let prev = prev.unwrap_or_default();
        let offered_swap = prev.swapped.as_ref().is_some_and(|swap| {
            prev.offered_commit.as_deref().is_some_and(|commit| swap.commit == short(commit))
                // A swap reconstructed from an older pending record has second precision.
                && prev.seen_at.is_some_and(|at| swap.at / 1000 >= at / 1000)
        });
        // An offerless failure can bridge two checks for an active offer. A
        // completed or withdrawn offer must not be reopened by that failure.
        let open = !offered_swap
            && prev.seen_at.is_some()
            && matches!(prev.outcome.as_str(), "held" | "busy" | "off" | "failed");
        let mut look = Look { at, reason: None, ..prev };
        let offered_commit = match &seen {
            Seen::Swapped(commit) => Some(commit.as_str()),
            _ => offered_commit,
        };
        if let Some(commit) = offered_commit {
            if !open || look.offered_commit.as_deref() != Some(commit) {
                look.offered_commit = Some(commit.to_owned());
                look.seen_at = Some(at);
                look.waited = None;
            }
        } else if !offered_swap
            && (!open || matches!(seen, Seen::Current | Seen::Older | Seen::RolledBackBefore))
        {
            look.offered_commit = None;
            look.seen_at = None;
            look.waited = None;
        }
        look.outcome = match seen {
            Seen::Current => "current".to_owned(),
            Seen::Older => "older".to_owned(),
            Seen::RolledBackBefore => "rolled-back-before".to_owned(),
            Seen::Off => "off".to_owned(),
            Seen::Failed(step) => {
                look.reason = Some(step.to_owned());
                "failed".to_owned()
            }
            Seen::Held(reason) => {
                look.waited = Some(format!("held:{reason}"));
                look.reason = Some(reason);
                "held".to_owned()
            }
            Seen::Busy(reason) => {
                look.waited = Some(format!("busy:{reason}"));
                look.reason = Some(reason);
                "busy".to_owned()
            }
            Seen::Swapped(commit) => {
                look.swapped = Some(Swap { commit: short(&commit), at, turns_lost: None });
                "swapped".to_owned()
            }
        };
        look
    }

    /// The look with the swap a pending update names (`commit`, flipped at
    /// `at` ms), when the look does not have that swap yet: its check did
    /// not live to save it.
    pub fn with_pending(look: Option<Look>, commit: &str, at: u64) -> Look {
        match look {
            Some(look) if look.swapped.as_ref().is_some_and(|s| s.commit == short(commit)) => look,
            prev => Look::next(prev, Seen::Swapped(commit.to_owned()), at, None),
        }
    }

    /// The look after the pending flip to `commit` (started at `started_at`
    /// ms) ended as `how` at `at` ms. The flip's swap is filled in first when
    /// its check did not live to save it.
    pub fn settle(look: Option<Look>, commit: &str, started_at: u64, how: Settle, at: u64) -> Look {
        let mut look = Look::with_pending(look, commit, started_at);
        look.settled = Some(Settled {
            commit: short(commit),
            outcome: match how {
                Settle::Updated => "updated",
                Settle::RolledBack => "rolled_back",
            }
            .to_owned(),
            at,
        });
        look
    }

    /// The look with `turns_lost` on the swap to `commit`; unchanged when its
    /// last swap is another build's (or none).
    pub fn with_turns_lost(mut self, commit: &str, turns_lost: Option<u32>) -> Look {
        if let Some(swap) = self.swapped.as_mut().filter(|s| s.commit == short(commit)) {
            swap.turns_lost = turns_lost;
        }
        self
    }

    /// The block the status report carries.
    pub fn to_json(&self) -> Value {
        serde_json::to_value(self).unwrap_or(Value::Null)
    }
}

/// The reason codes of a busy check's items: `connect-hold` makes it held;
/// otherwise a carrier session (attached, or a look that could not tell)
/// is `carrier`, an acpmux look that could not read is `unread`, and any
/// other item is a session mid-turn (`turn`), named by acpmux. The items
/// are the updater's own texts (`role.rs` `Outcome::Busy`).
pub fn busy_seen(items: &[String]) -> Seen {
    if items.iter().any(|i| i.starts_with("connect hold")) {
        return Seen::Held("connect-hold".to_owned());
    }
    let mut codes: Vec<&str> = items
        .iter()
        .map(|i| {
            if i.contains("carrier session") {
                "carrier"
            } else if i.starts_with("acpmux") || i.starts_with("no acpmux daemon") {
                "unread"
            } else {
                "turn"
            }
        })
        .collect();
    codes.sort_unstable();
    codes.dedup();
    if codes.is_empty() {
        codes.push("turn");
    }
    Seen::Busy(codes.join("+"))
}

/// The step a failed check or a first-ready `on_image` stopped at, as a fixed
/// code, from its own line (`role.rs` `stage_with`, `first_ready.rs` `step` and
/// `restore_step`): the line can carry paths and URLs, so only the code leaves
/// the machine. Without it a guest that stayed on the image's build said
/// `failed` and nothing else (staging bench runs 46260128612, 46310048540,
/// 46317956957: `image_behind`, `on_image` in 211 to 422 ms).
pub fn failed_step(why: &str) -> &'static str {
    const STEPS: [(&str, &[&str]); 15] = [
        ("disk-space", &[" bytes free; the update needs "]),
        ("download", &["downloading ", " bytes, not the channel's "]),
        ("channel-read", &["the channel was not read in time", "refusing ", "curl: ("]),
        ("lock", &["another update check runs"]),
        ("restart-gate", &["the restart gate: "]),
        ("bound", &["staged past the bound", "armed the guard past the bound"]),
        ("profile", &["building profile "]),
        ("record", &["recording the update: "]),
        ("guard", &["arming the guard: "]),
        ("flip", &["flipping to profile "]),
        ("stopped", &["the updater stopped"]),
        ("pending", &["an update is waiting for its health check"]),
        ("download-dir", &["/self-update/download: "]),
        ("older", &["the channel's build is older than this one"]),
        ("rolled-back", &["the channel's build was rolled back here"]),
    ];
    STEPS
        .iter()
        .find(|(_, needles)| needles.iter().any(|n| why.contains(n)))
        .map_or("other", |(code, _)| code)
}

/// One check's [`super::role::Outcome`] as codes.
#[cfg(target_os = "linux")]
pub fn seen_of(outcome: &super::role::Outcome) -> Seen {
    use super::role::Outcome;
    match outcome {
        Outcome::Off(_) => Seen::Off,
        Outcome::Current(_) => Seen::Current,
        Outcome::Older => Seen::Older,
        Outcome::RolledBackBefore => Seen::RolledBackBefore,
        Outcome::Staged(_) => Seen::Held("rollout".to_owned()),
        Outcome::Busy(items) => busy_seen(items),
        Outcome::Updating(commit) => Seen::Swapped(commit.clone()),
        Outcome::Failed(why) => Seen::Failed(failed_step(why)),
    }
}

/// Outcome for `update status` and Cloud (`look.rs`); `prefix`: the step.
pub(super) fn save_outcome(
    paths: &Paths,
    outcome: &super::role::Outcome,
    prefix: &str,
    offered_commit: Option<&str>,
) {
    let mut state = super::load_state(paths);
    let line = format!("{prefix}{}", outcome.line());
    if state.last.as_deref() != Some(line.as_str()) {
        eprintln!("cmux-host: updater: {line}");
    }
    state.last = Some(line);
    state.last_at = super::role::now();
    state.look = Some(Look::next(
        state.look.take(),
        seen_of(outcome),
        super::role::wall_ms(),
        offered_commit,
    ));
    let _ = super::save_state(paths, &state);
}

/// The `updater` block of the machine's next status report: the updater's
/// state plus a pending update's swap (seconds in the pending file, ms
/// here). None when this machine's updater never checked.
pub fn report(paths: &Paths) -> Option<Value> {
    let state = super::load_state(paths);
    let look = state.look;
    let look = match super::load_pending(paths) {
        Some(p) => Some(Look::with_pending(look, &p.commit, p.started_at.saturating_mul(1000))),
        None => look,
    };
    look.map(|l| {
        let mut report = l.to_json();
        if let (Some(first), Some(map)) = (state.first_ready, report.as_object_mut()) {
            map.insert(
                "first_ready".to_owned(),
                serde_json::to_value(first).unwrap_or(Value::Null),
            );
        }
        report
    })
}

/// The same block without its `at`: what makes a report due when it
/// changes. A check every 15 s that finds the same thing makes no report;
/// its time rides along with the next one.
pub fn report_key(block: &Option<Value>) -> Option<Value> {
    block.as_ref().map(|b| {
        let mut b = b.clone();
        if let Some(map) = b.as_object_mut() {
            map.remove("at");
        }
        b
    })
}

#[cfg(test)]
#[path = "look_tests.rs"]
mod tests;
