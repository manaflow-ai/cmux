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
//! 4. Full access: allow. Approved phones: a simulator (or emulator) is allowed, a real
//!    phone asks once and the answer can be remembered. Ask every time: ask
//!    once per agent session, simulators too.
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
    /// Simulators freely; a real phone asks the first time and can be remembered (the default).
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

/// A real-iPhone driver (`IPhoneDriverKind` in the app), in the order `auto`
/// tries them. Bluetooth is iPhone Use's way (owner, 2026-12-11); xctest and
/// mirroring stay for development, reached by the setting or a `driver`.
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Driver {
    /// A Bluetooth keyboard and pointer (AssistiveTouch), screen over the cable.
    Bluetooth,
    /// A UI-test runner on a phone in Developer Mode.
    Xctest,
    /// The Mac's iPhone Mirroring window.
    Mirroring,
}

impl Driver {
    /// The order `auto` tries them in.
    pub const ORDER: [Driver; 3] = [Driver::Bluetooth, Driver::Xctest, Driver::Mirroring];

    pub fn parse(text: &str) -> Option<Self> {
        Some(match text.trim().to_ascii_lowercase().as_str() {
            "xctest" | "developer" => Driver::Xctest,
            "bluetooth" => Driver::Bluetooth,
            "mirroring" => Driver::Mirroring,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Driver::Xctest => "xctest",
            Driver::Bluetooth => "bluetooth",
            Driver::Mirroring => "mirroring",
        }
    }
}

/// The setting `iphoneUse.driver`: which driver drives a real iPhone when an
/// agent names none. `Bluetooth` (the default) is the only one the app shows;
/// `Auto` takes the first ready one in [`Driver::ORDER`]; a named driver is the
/// only one used.
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum DriverSetting {
    #[default]
    Bluetooth,
    Auto,
    Xctest,
    Mirroring,
}

impl DriverSetting {
    pub const ALL: [DriverSetting; 4] = [
        DriverSetting::Bluetooth,
        DriverSetting::Auto,
        DriverSetting::Xctest,
        DriverSetting::Mirroring,
    ];

    pub fn parse(text: &str) -> Option<Self> {
        if text.trim() == "auto" {
            return Some(DriverSetting::Auto);
        }
        Driver::parse(text).map(DriverSetting::from)
    }

    pub fn as_str(self) -> &'static str {
        match self {
            DriverSetting::Auto => "auto",
            DriverSetting::Xctest => "xctest",
            DriverSetting::Bluetooth => "bluetooth",
            DriverSetting::Mirroring => "mirroring",
        }
    }

    pub fn driver(self) -> Option<Driver> {
        match self {
            DriverSetting::Auto => None,
            DriverSetting::Xctest => Some(Driver::Xctest),
            DriverSetting::Bluetooth => Some(Driver::Bluetooth),
            DriverSetting::Mirroring => Some(Driver::Mirroring),
        }
    }
}

impl From<Driver> for DriverSetting {
    fn from(driver: Driver) -> Self {
        match driver {
            Driver::Xctest => DriverSetting::Xctest,
            Driver::Bluetooth => DriverSetting::Bluetooth,
            Driver::Mirroring => DriverSetting::Mirroring,
        }
    }
}

/// Where a phone's driver choice came from.
#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DriverSource {
    /// The agent's (or the run's) `driver` argument.
    Named,
    /// The person's `iphoneUse.driver` setting.
    Setting,
    /// `auto`: the first ready driver.
    Auto,
}

/// The drivers to try for one call, in order. `pinned`: only `order[0]` may
/// drive the phone (a call that finds it not ready says its setup step rather
/// than falling back to another driver the person did not choose).
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct DriverPlan {
    pub order: Vec<Driver>,
    pub pinned: bool,
    pub source: DriverSource,
}

/// `iphone_use_driver_order`: an explicit `named` driver wins, then the
/// person's setting, else every driver in [`Driver::ORDER`].
pub fn driver_plan(named: Option<Driver>, setting: DriverSetting) -> DriverPlan {
    if let Some(driver) = named {
        return DriverPlan { order: vec![driver], pinned: true, source: DriverSource::Named };
    }
    match setting.driver() {
        Some(driver) => {
            DriverPlan { order: vec![driver], pinned: true, source: DriverSource::Setting }
        }
        None => {
            DriverPlan { order: Driver::ORDER.to_vec(), pinned: false, source: DriverSource::Auto }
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
                "iPhone Use is off on this Mac. The person can turn it on in Settings > Computer Use > \
                 iPhone Use (setting iphoneUse.mode)."
            }
            Refusal::NeverAllowed => {
                "The person chose Never for this phone. They can change it in Settings > Computer Use > \
                 iPhone Use."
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
