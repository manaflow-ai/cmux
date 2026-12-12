//! iPhone Use policy: whether an agent may look at or act on a phone, one
//! decision function for every route (an `ip_*` tool, `cmux phone ...`, a
//! script), mirroring Computer Use's (`cmux-computer-use` `policy.rs`).
//!
//! Order, first match wins:
//! 1. Listing phones and reading one's status (`Access::Discover`): allowed
//!    in every mode, so an agent can say why it may not go further.
//! 2. iPhone Use off: refuse.
//! 3. The person's saved "never" for the phone: refuse. Saved "always", or an
//!    approval for this agent session: allow.
//! 4. Full access: allow. Approved phones: a real iPhone asks once and the answer can be
//!    remembered. Ask every time: ask once per agent session.
//!
//! iPhone Use is for real iPhones (the owner, 2026-12-11): the `ip_*` tools list and pick only
//! those, and simulators are Computer Use's. A virtual phone (a simulator or emulator) a script
//! names is still let through under Approved phones without asking ([`virtual_phone`]); no
//! user-facing text promises it.
//!
//! The app shows the question (Allow Once / for this Session / Always / Deny),
//! records the answer with [`answer`] and keeps the saved approvals in its
//! settings store; this module holds no state.

use serde::{Deserialize, Serialize};

use crate::devices::{PhoneDeviceId, PhoneMode};

/// The iPhone Use mode (setting `iphoneUse.mode`).
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Mode {
    /// No agent sees or drives any phone.
    Off,
    /// Ask in each agent session before a phone is used.
    AskEveryTime,
    /// Each real iPhone asks the first time and the answer can be remembered (the default).
    #[default]
    ApprovedPhones,
    /// Every phone, no questions.
    FullAccess,
}

impl Mode {
    pub const ALL: [Mode; 4] =
        [Mode::Off, Mode::AskEveryTime, Mode::ApprovedPhones, Mode::FullAccess];

    pub fn parse(text: &str) -> Option<Self> {
        Some(match text.trim() {
            "off" => Mode::Off,
            "askEveryTime" | "ask_every_time" | "ask" => Mode::AskEveryTime,
            "approvedPhones" | "approved_phones" | "approved" => Mode::ApprovedPhones,
            "fullAccess" | "full_access" | "full" => Mode::FullAccess,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Mode::Off => "off",
            Mode::AskEveryTime => "askEveryTime",
            Mode::ApprovedPhones => "approvedPhones",
            Mode::FullAccess => "fullAccess",
        }
    }
}

/// What a call does with the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Access {
    /// Lists phones or reads one's state (no screen contents).
    Discover,
    /// Sees the screen: a screenshot or the accessibility tree.
    Look,
    /// Touches, keys, buttons, URLs, launching apps, booting.
    Act,
}

/// The person's remembered answers, by phone id (`sim:<udid>`, `dev:<udid>`).
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct SavedApprovals {
    pub always: Vec<String>,
    pub never: Vec<String>,
}

impl SavedApprovals {
    fn has(list: &[String], id: &str) -> bool {
        list.iter().any(|entry| entry.eq_ignore_ascii_case(id))
    }
    pub fn is_always(&self, id: &str) -> bool {
        Self::has(&self.always, id)
    }
    pub fn is_never(&self, id: &str) -> bool {
        Self::has(&self.never, id)
    }
    pub fn set_always(&mut self, id: &str) {
        self.never.retain(|entry| !entry.eq_ignore_ascii_case(id));
        if !self.is_always(id) {
            self.always.push(id.to_owned());
        }
    }
    pub fn set_never(&mut self, id: &str) {
        self.always.retain(|entry| !entry.eq_ignore_ascii_case(id));
        if !self.is_never(id) {
            self.never.push(id.to_owned());
        }
    }
    pub fn forget(&mut self, id: &str) {
        self.always.retain(|entry| !entry.eq_ignore_ascii_case(id));
        self.never.retain(|entry| !entry.eq_ignore_ascii_case(id));
    }
}

/// Why a call is refused; `code` is what agents and the MCP tools see.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Refusal {
    Off,
    NeverAllowed,
    UnknownPhone,
}

impl Refusal {
    pub fn code(self) -> &'static str {
        match self {
            Refusal::Off => "iphone_use_off",
            Refusal::NeverAllowed => "phone_never_allowed",
            Refusal::UnknownPhone => "unknown_phone",
        }
    }

    /// One sentence for the agent, saying what the person can change.
    pub fn message(self) -> &'static str {
        match self {
            Refusal::Off => {
                "iPhone Use is off on this Mac. The person can turn it on in Settings > iPhone Use \
                 (setting iphoneUse.mode)."
            }
            Refusal::NeverAllowed => {
                "The person chose Never for this phone. They can change it in Settings > iPhone Use."
            }
            Refusal::UnknownPhone => {
                "That is not a phone id. Use an id from ip_list_phones (sim:<udid> or dev:<udid>)."
            }
        }
    }
}

/// The decision for one call.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    Allow,
    /// Ask the person; `remember`: whether "Always" is offered.
    Ask {
        remember: bool,
    },
    Deny(Refusal),
}

/// One call to decide.
#[derive(Clone, Copy, Debug)]
pub struct Request<'a> {
    pub mode: Mode,
    /// The phone id (`sim:<udid>`, `dev:<udid>`).
    pub phone: &'a str,
    pub access: Access,
    pub saved: &'a SavedApprovals,
    /// This agent session already has an approval for the phone.
    pub session_approved: bool,
}

/// A phone that lives on this Mac (a simulator, an Android emulator, a VM): nothing
/// of the person's is on it, so Approved phones lets agents use it without asking.
pub fn virtual_phone(mode: PhoneMode) -> bool {
    matches!(mode, PhoneMode::Simulator | PhoneMode::Emulator | PhoneMode::VirtualMachine)
}

/// `iphone_use_decide`: allow, ask or deny one call (see the module docs).
pub fn decide(request: &Request<'_>) -> Decision {
    if request.access == Access::Discover {
        return Decision::Allow;
    }
    if request.mode == Mode::Off {
        return Decision::Deny(Refusal::Off);
    }
    let Some(id) = PhoneDeviceId::parse(request.phone) else {
        return Decision::Deny(Refusal::UnknownPhone);
    };
    if request.saved.is_never(request.phone) {
        return Decision::Deny(Refusal::NeverAllowed);
    }
    if request.saved.is_always(request.phone) || request.session_approved {
        return Decision::Allow;
    }
    match request.mode {
        Mode::FullAccess => Decision::Allow,
        Mode::ApprovedPhones if virtual_phone(id.mode) => Decision::Allow,
        Mode::ApprovedPhones => Decision::Ask { remember: true },
        Mode::AskEveryTime => Decision::Ask { remember: false },
        Mode::Off => Decision::Deny(Refusal::Off),
    }
}

/// How the person answered an approval prompt (`phone.approve`'s `decision`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Answer {
    /// This one call.
    Once,
    /// Every call of this agent session to this phone.
    Session,
    /// Remembered: every agent, until forgotten.
    Always,
    /// Refuse this call.
    Deny,
    /// Remembered refusal: every agent, until forgotten.
    Never,
}

impl Answer {
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text.trim() {
            "once" | "allowOnce" => Answer::Once,
            "session" | "allowSession" => Answer::Session,
            "always" | "allowAlways" => Answer::Always,
            "deny" => Answer::Deny,
            "never" => Answer::Never,
            _ => return None,
        })
    }
}

/// What an answer does: whether this call goes, whether the session keeps an
/// approval for the phone, and the saved approvals after it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Answered {
    pub allowed: bool,
    pub session: bool,
    pub saved: SavedApprovals,
}

/// Applies the person's `answer` for `phone`. `remember` is the prompt's: an
/// "Always" or "Never" to a prompt that did not offer remembering (Ask every
/// time) counts for the session only, so the mode stays what the person chose.
pub fn answer(phone: &str, answer: Answer, remember: bool, saved: &SavedApprovals) -> Answered {
    let mut saved = saved.clone();
    let (allowed, session) = match answer {
        Answer::Once => (true, false),
        Answer::Session => (true, true),
        Answer::Always => {
            if remember {
                saved.set_always(phone);
            }
            (true, true)
        }
        Answer::Deny => (false, false),
        Answer::Never => {
            if remember {
                saved.set_never(phone);
            }
            (false, false)
        }
    };
    Answered { allowed, session, saved }
}
