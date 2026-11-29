//! Where a toast asked for goes: a card over the window, or only the toast log (`CmuxToastCenter.notices`,
//! one JSON line each, read by `cmux debug toast`). `toast.route`.
//!
//! Leo, 2026-11-28: "i just dont think toasts all the time popping up is really that
//! useful/interesting/actionable. and it's also kinda ugly and non parseable".

use super::ToastTone;
use serde::{Deserialize, Serialize};

/// Who raised a toast (CmuxToast.Cause).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ToastCause {
    /// The person's own click, key, menu or palette run.
    Person,
    /// An agent, a script, the CLI, a daemon event, a timer, a launch.
    Background,
}

/// What the route reads of one toast and the center.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RouteRequest {
    pub cause: ToastCause,
    /// Settings > Advanced > Experiments > Quiet Toasts (`experiments.quietToasts`, off by default).
    #[serde(default)]
    pub quiet: bool,
    /// An action that is not Details (Undo, Retry, Reopen, Open), or a prompt's second choice.
    #[serde(default)]
    pub has_real_action: bool,
    #[serde(default)]
    pub tone: Option<ToastTone>,
    /// A run's progress card (Moving to Cloud, its step).
    #[serde(default)]
    pub working: bool,
    /// It waits for the person's answer (CmuxToast.untilClosed).
    #[serde(default)]
    pub until_closed: bool,
    /// It echoes a live change the person is making (a zoom percent, a density level).
    #[serde(default)]
    pub keeps_duration: bool,
    /// It is the result of a working card showing now: the card the person watched turns into it.
    #[serde(default)]
    pub resolves_working: bool,
}

/// Where the toast goes, and why it went to the log.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ToastRoute {
    /// A card over the window.
    Show,
    /// Raised by something other than the person, with nothing to do: the log only.
    LogBackground,
    /// Quiet Toasts is on and the toast has nothing for the person to do or answer: the log only.
    LogQuiet,
}

impl ToastRoute {
    pub fn shows(self) -> bool {
        self == Self::Show
    }

    /// The `why` a logged notice's JSON line carries; none for a shown toast.
    pub fn why(self) -> Option<&'static str> {
        match self {
            Self::Show => None,
            Self::LogBackground => Some("background"),
            Self::LogQuiet => Some("quiet"),
        }
    }
}

impl RouteRequest {
    /// A background toast shows only with a real action. With Quiet Toasts on, a person's toast also shows
    /// only when it has something to do or say back: a real action, an error (why the click did nothing), a
    /// run's progress or its result, a prompt that waits, or the echo of a change being made. A plain
    /// confirmation ("Copied", "Saved", "Moved") goes to the log.
    pub fn route(&self) -> ToastRoute {
        if self.has_real_action {
            return ToastRoute::Show;
        }
        if self.cause == ToastCause::Background {
            return ToastRoute::LogBackground;
        }
        if !self.quiet {
            return ToastRoute::Show;
        }
        let tone = self.tone.unwrap_or(ToastTone::Neutral);
        let answers = tone == ToastTone::Error
            || tone == ToastTone::Working
            || self.working
            || self.resolves_working
            || self.until_closed
            || self.keeps_duration;
        if answers {
            ToastRoute::Show
        } else {
            ToastRoute::LogQuiet
        }
    }
}
