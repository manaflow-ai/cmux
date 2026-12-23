//! iPhone Use's two ways to reach a real iPhone, what each needs and which one a phone uses.
//!
//! - **Cable**: live screen, real touches, buttons and keys over the USB cable through Xcode's
//!   CoreDevice. Needs Xcode installed and opened once, the phone plugged in and trusted,
//!   Developer Mode on, and the phone's developer tools ready (its developer disk image usable,
//!   and the phone offering a media stream and a touch digitizer). No AssistiveTouch.
//! - **Bluetooth**: this Mac acts as a Bluetooth keyboard and pointer the phone follows with
//!   AssistiveTouch; the screen still comes over the cable. Its own steps stay the app's
//!   (`IPhoneBluetoothStatus`).
//!
//! The person's setting `iphoneUse.connection` ([`Preference`]) is one for the Mac, not per phone:
//! Automatic (the default) already decides per phone from that phone's Cable checks, and a choice
//! row is what every settings surface (page, palette, CLI, MCP) can edit.
//!
//! The app runs the tools (`devicectl --version`, `device info details`, `device info
//! ddiServices`, `list devices`, the CoreDevice framework's folder) and passes their output here as
//! [`CableReadings`]; [`cable_facts`] reads them, [`cable_steps`] makes the checklist and
//! [`choose`] picks the connection with its reason. Pure: no process, file or clock here.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The features a phone must offer for Cable: its screen as a media stream and touches through
/// its digitizer (`devicectl` capabilities' `featureIdentifier`).
pub const CABLE_FEATURES: [&str; 2] = [
    "com.apple.coredevice.feature.startmediastream",
    "com.apple.coredevice.feature.remote.hid.digitizer",
];

/// The setting `iphoneUse.connection`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Preference {
    /// Cable when every Cable step is done (and this app has the Cable driver), else Bluetooth.
    #[default]
    Automatic,
    Cable,
    Bluetooth,
}

impl Preference {
    pub const ALL: [Preference; 3] =
        [Preference::Automatic, Preference::Cable, Preference::Bluetooth];

    /// The setting's value; anything else is Automatic's caller's call (`None`).
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text.trim() {
            "automatic" | "auto" => Preference::Automatic,
            "cable" | "usb" => Preference::Cable,
            "bluetooth" => Preference::Bluetooth,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Preference::Automatic => "automatic",
            Preference::Cable => "cable",
            Preference::Bluetooth => "bluetooth",
        }
    }
}

/// The way a phone is reached.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Connection {
    Cable,
    Bluetooth,
}

/// Cable's setup steps, in the order the person does them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CableStep {
    /// Xcode installed and opened once (its CoreDevice framework is installed and `devicectl` answers).
    Xcode,
    /// Plugged in, unlocked, Trust tapped (the Bluetooth checklist's `trust` step too).
    Trust,
    /// Developer Mode on (the Bluetooth checklist's `developerMode` step too).
    DeveloperMode,
    /// The phone's developer disk image is usable and it offers [`CABLE_FEATURES`].
    DeveloperTools,
}

impl CableStep {
    pub const ALL: [CableStep; 4] =
        [CableStep::Xcode, CableStep::Trust, CableStep::DeveloperMode, CableStep::DeveloperTools];
}

/// A checklist step's state: done, the one to do now, unread (the tool did not answer, so cmux
/// can't tell yet), or still to come.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StepState {
    Done,
    Current,
    Unknown,
    Todo,
}

/// The tools' raw answers for one phone, as the app read them.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
pub struct CableReadings {
    /// Whether `/Library/Developer/PrivateFrameworks/CoreDevice.framework` exists (Xcode's first
    /// launch installs it).
    pub core_device_framework: bool,
    /// `xcrun devicectl --version`'s output when it exited 0; `None` when it failed or never ran.
    pub devicectl_version: Option<String>,
    /// Whether the phone answers over the cable (lockdown: wired and Trust tapped); `None` unread.
    /// The app passes `Some(false)` when no real iPhone is connected.
    pub trusted: Option<bool>,
    /// Developer Mode as lockdown reported it, for when `details` could not be read.
    pub lockdown_developer_mode: Option<bool>,
    /// `devicectl device info details --device UDID --json-output -` output.
    pub details: Option<String>,
    /// `devicectl device info ddiServices --device UDID --json-output -` output.
    pub ddi_services: Option<String>,
    /// `devicectl list devices --json-output -` output.
    pub list: Option<String>,
    /// The phone's UDID, which picks its entry in `list`.
    pub udid: Option<String>,
}

/// What the readings say about each Cable step: `Some(true)` done, `Some(false)` not done,
/// `None` unread.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct CableFacts {
    pub xcode: Option<bool>,
    pub trusted: Option<bool>,
    pub developer_mode: Option<bool>,
    pub developer_tools: Option<bool>,
    /// The [`CABLE_FEATURES`] the phone does not offer (for agents: why developer tools are not
    /// ready); empty when they are all there or unread.
    pub missing_features: Vec<String>,
}

impl CableFacts {
    pub fn get(&self, step: CableStep) -> Option<bool> {
        match step {
            CableStep::Xcode => self.xcode,
            CableStep::Trust => self.trusted,
            CableStep::DeveloperMode => self.developer_mode,
            CableStep::DeveloperTools => self.developer_tools,
        }
    }

    /// The first step that is not done (unread or missing), with its state; `None` when all are done.
    pub fn blocker(&self) -> Option<(CableStep, StepState)> {
        CableStep::ALL.into_iter().find_map(|step| match self.get(step) {
            Some(true) => None,
            Some(false) => Some((step, StepState::Current)),
            None => Some((step, StepState::Unknown)),
        })
    }

    pub fn is_ready(&self) -> bool {
        self.blocker().is_none()
    }
}

/// `devicectl device info details`' facts for Cable.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DetailsFacts {
    /// `deviceProperties.developerModeStatus`: enabled or disabled; `None` absent or other.
    pub developer_mode: Option<bool>,
    /// `deviceProperties.ddiServicesAvailable`.
    pub ddi_services_available: Option<bool>,
    /// `connectionProperties.pairingState == "paired"`; `None` when absent.
    pub paired: Option<bool>,
    /// Every `capabilities[].featureIdentifier`.
    pub features: Vec<String>,
}

fn features(device: &Value) -> Vec<String> {
    device["capabilities"]
        .as_array()
        .map(|all| {
            all.iter().filter_map(|c| c["featureIdentifier"].as_str().map(str::to_owned)).collect()
        })
        .unwrap_or_default()
}

/// Reads `devicectl device info details --json-output` output; `None` when it is no such output
/// (a failed run's error document has no `result`).
pub fn parse_details(output: &str) -> Option<DetailsFacts> {
    let root: Value = serde_json::from_str(output).ok()?;
    let result = root.get("result").filter(|r| r.is_object())?;
    let device = &result["deviceProperties"];
    let developer_mode = match device["developerModeStatus"].as_str() {
        Some("enabled") => Some(true),
        Some("disabled") => Some(false),
        _ => None,
    };
    let paired = result["connectionProperties"]["pairingState"].as_str().map(|s| s == "paired");
    Some(DetailsFacts {
        developer_mode,
        ddi_services_available: device["ddiServicesAvailable"].as_bool(),
        paired,
        features: features(result),
    })
}

/// Reads `devicectl device info ddiServices --json-output` output: `result.ddiMetadata.isUsable`.
pub fn parse_ddi_usable(output: &str) -> Option<bool> {
    let root: Value = serde_json::from_str(output).ok()?;
    root["result"]["ddiMetadata"]["isUsable"].as_bool()
}

/// The capabilities `devicectl list devices --json-output` lists for `udid` (matched against
/// `hardwareProperties.udid` or the CoreDevice `identifier`); `None` when the phone is not in it.
/// A phone whose tunnel is down lists only a few; `device info details` connects and lists all.
pub fn list_features(output: &str, udid: &str) -> Option<Vec<String>> {
    let root: Value = serde_json::from_str(output).ok()?;
    let devices = root["result"]["devices"].as_array()?;
    let wanted = |device: &&Value| {
        [&device["hardwareProperties"]["udid"], &device["identifier"]]
            .into_iter()
            .any(|id| id.as_str().is_some_and(|id| id.eq_ignore_ascii_case(udid)))
    };
    devices.iter().find(wanted).map(features)
}

/// What the readings say about each Cable step. The phone's steps are read only once the one
/// before is known to be done: a phone that is not trusted reads as not trusted, not as
/// Developer Mode off.
pub fn cable_facts(readings: &CableReadings) -> CableFacts {
    let version_answered =
        readings.devicectl_version.as_deref().is_some_and(|v| !v.trim().is_empty());
    let xcode = Some(readings.core_device_framework && version_answered);
    let details = readings.details.as_deref().and_then(parse_details);
    let trusted = match readings.trusted {
        Some(trusted) => Some(trusted),
        None => details.as_ref().and_then(|d| d.paired),
    };
    let developer_mode =
        details.as_ref().and_then(|d| d.developer_mode).or(readings.lockdown_developer_mode);
    let mut features: Vec<String> =
        details.as_ref().map(|d| d.features.clone()).unwrap_or_default();
    if let (Some(list), Some(udid)) = (readings.list.as_deref(), readings.udid.as_deref()) {
        for feature in list_features(list, udid).unwrap_or_default() {
            if !features.contains(&feature) {
                features.push(feature);
            }
        }
    }
    let missing: Vec<String> = CABLE_FEATURES
        .iter()
        .filter(|f| !features.iter().any(|have| have == *f))
        .map(|f| (*f).to_owned())
        .collect();
    let ddi = readings
        .ddi_services
        .as_deref()
        .and_then(parse_ddi_usable)
        .or_else(|| details.as_ref().and_then(|d| d.ddi_services_available));
    // Features read from somewhere: details answered, or the list named the phone with some.
    let features_read = details.is_some() || !features.is_empty();
    let developer_tools = match ddi {
        Some(false) => Some(false),
        Some(true) if features_read => Some(missing.is_empty()),
        _ => None,
    };
    let mut facts = CableFacts {
        xcode,
        trusted,
        developer_mode,
        developer_tools,
        missing_features: if developer_tools == Some(false) { missing } else { Vec::new() },
    };
    // A step after one that is not done can't be read meaningfully (no Xcode: no devicectl, so no
    // details); it stays unread rather than looking missing.
    let mut blocked = false;
    for step in CableStep::ALL {
        let value = facts.get(step);
        if blocked {
            match step {
                CableStep::Xcode => facts.xcode = None,
                CableStep::Trust => facts.trusted = None,
                CableStep::DeveloperMode => facts.developer_mode = None,
                CableStep::DeveloperTools => {
                    facts.developer_tools = None;
                    facts.missing_features.clear();
                }
            }
        } else if value != Some(true) {
            blocked = true;
        }
    }
    facts
}

/// One row of Cable's checklist.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct StepRow {
    pub id: CableStep,
    pub state: StepState,
}

/// Cable's checklist: steps before the first one not done are done, that one is current (or
/// unknown, while it can't be read), the rest still to come.
pub fn cable_steps(facts: &CableFacts) -> Vec<StepRow> {
    let blocker = facts.blocker();
    let at = blocker.and_then(|(step, _)| CableStep::ALL.iter().position(|s| *s == step));
    CableStep::ALL
        .into_iter()
        .enumerate()
        .map(|(index, id)| {
            let state = match (at, blocker) {
                (None, _) => StepState::Done,
                (Some(at), _) if index < at => StepState::Done,
                (Some(at), Some((_, state))) if index == at => state,
                _ => StepState::Todo,
            };
            StepRow { id, state }
        })
        .collect()
}

/// Why a phone uses the connection it does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    /// The person chose this connection in Settings.
    Chosen,
    /// Automatic: every Cable step is done.
    CableReady,
    /// Automatic: a Cable step is not done (`step`), so Bluetooth.
    CableStep,
    /// Automatic: a Cable step can't be read yet (`step`), so Bluetooth for now.
    CableChecking,
    /// This app has no Cable driver yet, so Bluetooth (Automatic) or nothing works (Cable chosen).
    CableNotAvailable,
}

/// The connection a phone uses and why.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct Choice {
    pub connection: Connection,
    pub preference: Preference,
    pub reason: Reason,
    /// The Cable step that decided it (not done, or unread); `None` when Cable is ready or was
    /// not considered.
    pub step: Option<CableStep>,
    /// Whether every Cable step is done.
    pub cable_ready: bool,
}

/// Picks the connection: the person's choice when they made one, else Cable when every Cable step
/// is done and the Cable driver is registered and answered ready for the phone (`cable_driver`),
/// else Bluetooth. A Cable choice is
/// kept even while its steps are not done (no silent switch to Bluetooth); `step` says which is left.
pub fn choose(preference: Preference, facts: &CableFacts, cable_driver: bool) -> Choice {
    let blocker = facts.blocker();
    let cable_ready = blocker.is_none();
    let step = blocker.map(|(step, _)| step);
    let (connection, reason, step) = match preference {
        Preference::Bluetooth => (Connection::Bluetooth, Reason::Chosen, None),
        Preference::Cable if !cable_driver => (Connection::Cable, Reason::CableNotAvailable, step),
        Preference::Cable => (Connection::Cable, Reason::Chosen, step),
        Preference::Automatic if !cable_driver => {
            (Connection::Bluetooth, Reason::CableNotAvailable, None)
        }
        Preference::Automatic => match blocker {
            None => (Connection::Cable, Reason::CableReady, None),
            Some((step, StepState::Unknown)) => {
                (Connection::Bluetooth, Reason::CableChecking, Some(step))
            }
            Some((step, _)) => (Connection::Bluetooth, Reason::CableStep, Some(step)),
        },
    };
    Choice { connection, preference, reason, step, cable_ready }
}

/// One sentence for agents (`ip_status`'s `connection.message`), English: agents read it.
pub fn message(choice: &Choice) -> String {
    let step = |step: Option<CableStep>| match step {
        Some(CableStep::Xcode) => "Xcode is not installed or has not been opened once on this Mac",
        Some(CableStep::Trust) => "the iPhone is not plugged in and trusted",
        Some(CableStep::DeveloperMode) => "Developer Mode is off on the iPhone",
        Some(CableStep::DeveloperTools) => "the iPhone's developer tools are not ready yet",
        None => "a Cable step is not done",
    };
    match (choice.connection, choice.reason) {
        (Connection::Bluetooth, Reason::Chosen) => {
            "Bluetooth, as the person chose in Settings > iPhone Use.".into()
        }
        (Connection::Cable, Reason::Chosen) if choice.cable_ready => {
            "Cable, as the person chose in Settings > iPhone Use.".into()
        }
        (Connection::Cable, Reason::Chosen) => format!(
            "Cable, as the person chose in Settings > iPhone Use, but it is not ready: {}.",
            step(choice.step)
        ),
        (Connection::Cable, Reason::CableReady) => {
            "Cable: every Cable step is done, so touches, buttons and keys go over the USB cable."
                .into()
        }
        (_, Reason::CableStep) => format!("Bluetooth, because {}.", step(choice.step)),
        (_, Reason::CableChecking) => "Bluetooth while cmux checks the Cable steps.".into(),
        (Connection::Cable, Reason::CableNotAvailable) => {
            "Cable is chosen in Settings > iPhone Use, but this version of cmux can't use it yet."
                .into()
        }
        (Connection::Bluetooth, Reason::CableNotAvailable) => {
            "Bluetooth, because this version of cmux can't use Cable yet.".into()
        }
        (Connection::Bluetooth, Reason::CableReady) => "Bluetooth.".into(),
    }
}

/// The `iphone_connection` op's reply: `{steps: [{id, state}], choice: {connection, preference,
/// reason, step, cable_ready}, message}`.
pub fn reply(preference: Preference, facts: &CableFacts, cable_driver: bool) -> Value {
    let choice = choose(preference, facts, cable_driver);
    serde_json::json!({
        "steps": cable_steps(facts),
        "choice": choice,
        "message": message(&choice),
    })
}

#[cfg(test)]
#[path = "connection_tests.rs"]
mod tests;
