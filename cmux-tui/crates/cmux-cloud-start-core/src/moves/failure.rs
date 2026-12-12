//! Plain failure classification and Retry decisions for Move to Cloud, Bring Back Local, and
//! Move to Another Machine. Pure: the app or CLI hands the failing step, machine name, CLI answer
//! (or thrown error), and default retry target here; this names the failing step, keeps the
//! underlying error's own words, states clearly where the chat stands (`stayed`, `unresolved`, or
//! `landedNeedsTab`), and decides what Retry does.

use serde::{Deserialize, Serialize};

use super::cli::{Answer, BAD_ANSWER};
use super::ledger::Retry;

/// The error code `cmux link agent move` / `cmux link seed` returns when a daemon is too old.
pub const OUTDATED_CODE: &str = "machine_outdated";
/// The error code a folder copy returns when the folder exceeds the copy limits.
pub const TOO_LARGE_CODE: &str = "copy.too_large";

/// Which move direction failed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Direction {
    /// This Mac to a Cloud machine.
    #[default]
    Move,
    /// A Cloud machine back to this Mac.
    BringBack,
    /// One Cloud machine to another Cloud machine.
    ToMachine,
}

/// High-level app stage running when the failure happened (fallback when the CLI answer has no
/// finer `failed_step`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Stage {
    Folder,
    Machine,
    Copy,
    #[default]
    Agent,
    Tab,
}

/// Clear end state of the chat after a failure: never half-moved or ambiguous.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    /// The chat stayed where it started, unfrozen and usable there.
    Stayed,
    /// The move did not confirm its end (e.g. connection or app died mid-begin/finish/commit);
    /// Retry resolves the recorded move first, then finishes or gives it back.
    Unresolved,
    /// The chat already landed on the target; Retry only opens its tab there.
    LandedNeedsTab,
}

/// Facts about one failed move step.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Request {
    pub direction: Direction,
    pub stage: Stage,
    pub machine: String,
    pub answer: Option<Answer>,
    pub raw_error: Option<String>,
    pub retry_target: Option<Retry>,
    pub asked_first: bool,
}

/// What the person sees and what Retry does.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Verdict {
    pub outcome: Outcome,
    /// Canonical failing step key (e.g. `begin`, `frozen_sync`, `receive`, `copy`, `finish`).
    pub step: String,
    /// Plain-English name of the failing step.
    pub step_label: String,
    /// The underlying error's own words, when present.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// Plain message naming where the chat is, the failing step, and its own words.
    pub message: String,
    /// What Retry does; `None` only for permanent refusals that retrying cannot change.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<Retry>,
    /// Label for the retry action (`Retry`, `Update Machine`, `Ask first, then bring back`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_label: Option<String>,
}

/// Canonical step key from the CLI answer's `failed_step`, falling back to the outer app `stage`.
pub fn step_key(stage: Stage, answer: Option<&Answer>) -> String {
    if let Some(step) =
        answer.and_then(|a| a.failed_step.as_deref()).map(str::trim).filter(|s| !s.is_empty())
    {
        return step.to_owned();
    }
    match stage {
        Stage::Folder => "folder",
        Stage::Machine => "machine",
        Stage::Copy => "sync",
        Stage::Agent => "agent",
        Stage::Tab => "tab",
    }
    .to_owned()
}

/// Plain-English name for a failing move step.
pub fn step_label(step: &str, direction: Direction) -> String {
    match step {
        "folder" => "checking the folder".to_owned(),
        "machine" => "reaching the machine".to_owned(),
        "state" => "checking move state".to_owned(),
        "resolve" => "checking the previous move".to_owned(),
        "gate" => "checking machine compatibility".to_owned(),
        "bulk_sync" | "sync" => match direction {
            Direction::BringBack => "copying the folder back".to_owned(),
            Direction::Move | Direction::ToMachine => "copying the folder".to_owned(),
        },
        "connect" => "connecting to the source".to_owned(),
        "begin" => "freezing the chat".to_owned(),
        "frozen_sync" => "copying the folder's last changes".to_owned(),
        "receive" => match direction {
            Direction::BringBack => "preparing this Mac for the chat".to_owned(),
            Direction::Move | Direction::ToMachine => {
                "preparing the machine for the chat".to_owned()
            }
        },
        "copy" => "transferring the chat".to_owned(),
        "finish" => match direction {
            Direction::BringBack => "finishing the chat on this Mac".to_owned(),
            Direction::Move | Direction::ToMachine => {
                "finishing the chat on the machine".to_owned()
            }
        },
        "commit" => "closing the chat on the source".to_owned(),
        "give_back" => "returning the chat to where it started".to_owned(),
        "agent" => match direction {
            Direction::BringBack => "bringing the chat back".to_owned(),
            Direction::Move | Direction::ToMachine => "moving the chat".to_owned(),
        },
        "tab" => "opening the chat's tab".to_owned(),
        other => other.replace('_', " "),
    }
}

fn clean_detail(text: Option<&str>) -> Option<String> {
    let trimmed = text?.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(trimmed.trim_end_matches('.').to_owned())
}

fn detail_of(request: &Request) -> Option<String> {
    request
        .answer
        .as_ref()
        .and_then(|a| clean_detail(a.error.as_deref()))
        .or_else(|| clean_detail(request.raw_error.as_deref()))
        .or_else(|| request.answer.as_ref().and_then(|a| clean_detail(a.error_code.as_deref())))
}

fn retry_with_update(retry: Option<Retry>) -> Option<Retry> {
    retry.map(|r| match r {
        Retry::Move { machine_id }
        | Retry::AskFirst { machine_id }
        | Retry::Update { machine_id } => Retry::Update { machine_id },
        Retry::Show { shown } => Retry::Show { shown },
    })
}

fn retry_with_ask_first(retry: Option<Retry>) -> Option<Retry> {
    retry.map(|r| match r {
        Retry::Move { machine_id } => Retry::AskFirst { machine_id },
        other => other,
    })
}

fn where_it_stayed(direction: Direction, machine: &str) -> String {
    match direction {
        Direction::Move => "The chat stayed on this Mac".to_owned(),
        Direction::BringBack | Direction::ToMachine => {
            if machine.trim().is_empty() {
                "The chat stayed where it was".to_owned()
            } else {
                format!("The chat stayed on {machine}")
            }
        }
    }
}

fn format_with_step(lead: &str, label: &str, detail: Option<&str>, tail: &str) -> String {
    let mut out = format!("{lead} (failed while {label}");
    if let Some(detail) = detail {
        out.push_str(": ");
        out.push_str(detail);
    }
    out.push_str(").");
    if !tail.is_empty() {
        out.push(' ');
        out.push_str(tail);
    }
    out
}

/// Classifies a move failure into a clear end state, plain message naming the failing step and
/// its underlying error words, and a Retry action whenever recovery is possible.
pub fn classify(request: &Request) -> Verdict {
    let answer = request.answer.as_ref();
    let code = answer.and_then(|a| a.error_code.as_deref());
    let side = answer.and_then(|a| a.side.as_deref());
    let detail = detail_of(request);
    let step = step_key(request.stage, answer);
    let label = step_label(&step, request.direction);
    let machine = request.machine.trim();
    let machine_name = if machine.is_empty() { "the machine" } else { machine };

    // Opening the tab after the move already committed: Retry only opens the tab.
    if request.stage == Stage::Tab {
        let lead = match request.direction {
            Direction::BringBack => {
                "The chat is back on this Mac, but its tab didn't open".to_owned()
            }
            Direction::Move | Direction::ToMachine => {
                format!("The chat moved to {machine_name}, but its tab didn't open")
            }
        };
        return Verdict {
            outcome: Outcome::LandedNeedsTab,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
            message: format_with_step(&lead, &label, detail.as_deref(), "Retry to open it."),
            retry: request.retry_target.clone(),
            retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
        };
    }

    // Bring Back Local guard refusals (permission policy, mode, or unsupported agent family).
    if request.direction == Direction::BringBack
        && let Some(text) = detail.as_deref()
    {
        if text.contains("transfer.policy") {
            let (retry, retry_label, tail) = if request.asked_first {
                (
                    request.retry_target.clone(),
                    // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
                    request.retry_target.as_ref().map(|_| "Retry".to_owned()),
                    "Set the chat to ask first, then Retry.",
                )
            } else {
                let next = retry_with_ask_first(request.retry_target.clone());
                let lbl = next.as_ref().map(|_| "Ask first, then bring back".to_owned());
                // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
                (next, lbl, "Use \"Ask first, then bring back\" to narrow it and retry.")
            };
            let lead = format!(
                "{}: this chat approves actions without asking",
                where_it_stayed(request.direction, machine)
            );
            return Verdict {
                outcome: Outcome::Stayed,
                step,
                step_label: label.clone(),
                detail: detail.clone(),
                message: format_with_step(&lead, &label, detail.as_deref(), tail),
                retry,
                retry_label,
            };
        }
        if text.contains("transfer.mode") {
            let (retry, retry_label, tail) = if request.asked_first {
                (
                    request.retry_target.clone(),
                    // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
                    request.retry_target.as_ref().map(|_| "Retry".to_owned()),
                    "Pick an asking mode in the chat, then Retry.",
                )
            } else {
                let next = retry_with_ask_first(request.retry_target.clone());
                let lbl = next.as_ref().map(|_| "Ask first, then bring back".to_owned());
                // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
                (next, lbl, "Use \"Ask first, then bring back\" to narrow it and retry.")
            };
            let lead = format!(
                "{}: this chat's mode acts without asking",
                where_it_stayed(request.direction, machine)
            );
            return Verdict {
                outcome: Outcome::Stayed,
                step,
                step_label: label.clone(),
                detail: detail.clone(),
                message: format_with_step(&lead, &label, detail.as_deref(), tail),
                retry,
                retry_label,
            };
        }
        if text.contains("transfer.family") {
            let lead = format!(
                "{}: this agent can't take a chat back from Cloud yet",
                where_it_stayed(request.direction, machine)
            );
            return Verdict {
                outcome: Outcome::Stayed,
                step,
                step_label: label.clone(),
                detail: detail.clone(),
                message: format_with_step(&lead, &label, detail.as_deref(), ""),
                retry: None,
                retry_label: None,
            };
        }
    }

    // Remote machine too old: Retry updates it first.
    let remote_outdated = code == Some(OUTDATED_CODE)
        && match request.direction {
            Direction::Move | Direction::ToMachine => side != Some("source"),
            Direction::BringBack => side != Some("target"),
        };
    if remote_outdated {
        let retry = retry_with_update(request.retry_target.clone());
        let lead = format!(
            "{} because {machine_name} runs an older cmux",
            where_it_stayed(request.direction, machine)
        );
        return Verdict {
            outcome: Outcome::Stayed,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            message: format_with_step(
                &lead,
                &label,
                detail.as_deref(),
                "Update the machine to continue.",
            ),
            retry_label: retry.as_ref().map(|_| "Update Machine".to_owned()),
            retry,
        };
    }

    // Permanent non-retryable refusals (except ToMachine already pinned to a target).
    let permanent = matches!(
        code,
        Some(
            "agent_session.team_vm_blocked"
                | "agent_session.host_unverified"
                | TOO_LARGE_CODE
                | "machine_deleted"
        )
    );
    if permanent && request.direction != Direction::ToMachine {
        let lead = where_it_stayed(request.direction, machine);
        return Verdict {
            outcome: Outcome::Stayed,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            message: format_with_step(&lead, &label, detail.as_deref(), ""),
            retry: None,
            retry_label: None,
        };
    }

    // Sync conflict: files changed on both sides; nothing moved, Retry once settled.
    if code == Some("sync_conflict") {
        let conflicts = answer.map(|a| a.conflicts.as_slice()).unwrap_or(&[]);
        let lead = if conflicts.is_empty() {
            format!(
                "{} because files changed on both sides",
                where_it_stayed(request.direction, machine)
            )
        } else {
            format!(
                "{} because these files changed on both sides: {}",
                where_it_stayed(request.direction, machine),
                conflicts.join(", ")
            )
        };
        return Verdict {
            outcome: Outcome::Stayed,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
            message: format_with_step(&lead, &label, detail.as_deref(), "Settle them, then Retry."),
            retry: request.retry_target.clone(),
            retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
        };
    }

    // Unresolved move (lost answer after begin/finish/commit, crashed pump, or in-progress lock).
    let unresolved = matches!(code, Some("move_unresolved" | BAD_ANSWER | "move_in_progress"))
        || (request.stage == Stage::Agent && answer.is_none());
    if unresolved {
        let lead = match request.direction {
            Direction::BringBack => "The move back didn't finish, so the chat is paused",
            Direction::Move | Direction::ToMachine => {
                "The move didn't finish, so the chat is paused"
            }
        };
        return Verdict {
            outcome: Outcome::Unresolved,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
            message: format_with_step(lead, &label, detail.as_deref(), "Retry to finish it."),
            retry: request.retry_target.clone(),
            retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
        };
    }

    // Remote machine restarting (`agent_transfer.unavailable` on the remote side).
    let remote_restarting = code == Some("agent_transfer.unavailable")
        && match request.direction {
            Direction::Move | Direction::ToMachine => side == Some("target"),
            Direction::BringBack => side == Some("source"),
        };
    if remote_restarting {
        let lead = format!(
            "{machine_name} is restarting, so {}",
            where_it_stayed(request.direction, machine).to_lowercase()
        );
        return Verdict {
            outcome: Outcome::Stayed,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
            message: format_with_step(&lead, &label, detail.as_deref(), "Retry in a moment."),
            retry: request.retry_target.clone(),
            retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
        };
    }

    // Connection dropped (`source_unreachable` / `target_unreachable`).
    if matches!(code, Some("source_unreachable" | "target_unreachable")) {
        let lead = format!(
            "Lost the connection to {machine_name}, so {}",
            where_it_stayed(request.direction, machine).to_lowercase()
        );
        return Verdict {
            outcome: Outcome::Stayed,
            step,
            step_label: label.clone(),
            detail: detail.clone(),
            // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
            message: format_with_step(&lead, &label, detail.as_deref(), "Retry to move it."),
            retry: request.retry_target.clone(),
            retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
        };
    }

    // Every other recoverable failure: chat stayed cleanly where it started, name the failing
    // step and its underlying error words, and offer Retry.
    let lead = where_it_stayed(request.direction, machine);
    Verdict {
        outcome: Outcome::Stayed,
        step,
        step_label: label.clone(),
        detail: detail.clone(),
        // retry-prompt-ok: Retry re-runs the cloud move, which moves the chat and its files between machines: the person picks when, it never re-runs by itself
        message: format_with_step(&lead, &label, detail.as_deref(), "Retry to try again."),
        retry: request.retry_target.clone(),
        retry_label: request.retry_target.as_ref().map(|_| "Retry".to_owned()),
    }
}

#[cfg(test)]
#[path = "failure_tests.rs"]
mod tests;
