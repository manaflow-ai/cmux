//! Phones and their ids: `xcrun simctl list devices -j` and `xcrun devicectl
//! list devices --json-output -` (Swift `SimctlDeviceList`,
//! `DevicectlDeviceList`, `PhoneDeviceID`, `PhoneCapabilities.names`).
#[path = "devices_de.rs"]
mod de;

pub(crate) use de::OptStr;
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;

/// How a phone is run. The string form is the id's prefix.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PhoneMode {
    /// An iOS Simulator device, driven by `simctl`.
    #[serde(rename = "sim")]
    Simulator,
    /// A real iPhone paired over USB or Wi-Fi, driven by `devicectl`.
    #[serde(rename = "dev")]
    Device,
    /// An iOS virtual machine run by an external tool's local API.
    #[serde(rename = "vm")]
    VirtualMachine,
    /// An Android Virtual Device (by AVD name).
    #[serde(rename = "avd")]
    Emulator,
    /// A real Android phone, by its `adb` serial.
    #[serde(rename = "adb")]
    AndroidDevice,
}

impl PhoneMode {
    pub const ALL: [PhoneMode; 5] =
        [Self::Simulator, Self::Device, Self::VirtualMachine, Self::Emulator, Self::AndroidDevice];

    pub fn prefix(self) -> &'static str {
        match self {
            Self::Simulator => "sim",
            Self::Device => "dev",
            Self::VirtualMachine => "vm",
            Self::Emulator => "avd",
            Self::AndroidDevice => "adb",
        }
    }

    pub fn from_prefix(text: &str) -> Option<Self> {
        match text {
            "sim" => Some(Self::Simulator),
            "dev" => Some(Self::Device),
            "vm" => Some(Self::VirtualMachine),
            "avd" => Some(Self::Emulator),
            "adb" => Some(Self::AndroidDevice),
            _ => None,
        }
    }

    /// True for the Android modes, which the Android backend serves.
    pub fn is_android(self) -> bool {
        matches!(self, Self::Emulator | Self::AndroidDevice)
    }
}

/// A stable phone id: `sim:<udid>`, `dev:<udid>`, `vm:<name>`, `avd:<name>`, `adb:<serial>`.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhoneDeviceId {
    pub mode: PhoneMode,
    pub raw: String,
}

impl PhoneDeviceId {
    pub fn new(mode: PhoneMode, raw: impl Into<String>) -> Self {
        Self { mode, raw: raw.into() }
    }

    /// Parses the string form; None for any other text (an empty raw part included).
    pub fn parse(text: &str) -> Option<Self> {
        let (mode, raw) = text.split_once(':')?;
        let mode = PhoneMode::from_prefix(mode)?;
        if raw.is_empty() {
            return None;
        }
        Some(Self::new(mode, raw))
    }

    pub fn text(&self) -> String {
        prefixed_id(self.mode.prefix(), &self.raw)
    }
}

pub(crate) fn prefixed_id(prefix: &str, raw: &str) -> String {
    let mut out = String::with_capacity(prefix.len() + 1 + raw.len());
    out.push_str(prefix);
    out.push(':');
    out.push_str(raw);
    out
}

/// What a listed phone can do right now.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PhoneDeviceState {
    Shutdown,
    Booting,
    Ready,
    Disconnected,
    Unavailable { reason: String },
}

/// One listed phone. `id` is the string form.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PhoneDevice {
    pub id: String,
    pub name: String,
    pub model: String,
    pub os_version: String,
    pub state: PhoneDeviceState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<String>,
}

/// Why a tool's output could not be read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Unreadable(pub String);

/// `com.apple.CoreSimulator.SimRuntime.iOS-27-0` -> [27, 0]; None for other platforms.
pub fn ios_runtime(id: &str) -> Option<Vec<i64>> {
    let rest = id.strip_prefix("com.apple.CoreSimulator.SimRuntime.iOS-")?;
    let parts: Vec<i64> = rest
        .split('-')
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.parse().ok())
        .collect();
    (!parts.is_empty()).then_some(parts)
}

/// `...SimDeviceType.iPhone-18-Pro-Max` -> "iPhone 18 Pro Max". The type id,
/// not the user's name, so a renamed simulator still finds its frame.
pub fn simulator_model(type_id: Option<&str>, fallback: &str) -> String {
    let Some(rest) =
        type_id.and_then(|id| id.strip_prefix("com.apple.CoreSimulator.SimDeviceType."))
    else {
        return fallback.to_owned();
    };
    let mut words = rest.split('-').filter(|word| !word.is_empty());
    let Some(first @ ("iPhone" | "iPad")) = words.next() else {
        return fallback.to_owned();
    };
    let mut out = String::with_capacity(rest.len());
    out.push_str(first);
    for word in words {
        out.push(' ');
        out.push_str(word);
    }
    out
}

/// The phones of a `simctl list devices -j` listing: iOS runtimes only,
/// booted first, then newest runtime first, then by name.
pub fn simctl_devices(json: &[u8]) -> Result<Vec<PhoneDevice>, Unreadable> {
    let de::SimctlParsed { mut phones, runtimes } = de::parse_simctl(json)?;
    phones.sort_by(|(lhs, lhs_idx), (rhs, rhs_idx)| {
        let lhs_ready = lhs.state == PhoneDeviceState::Ready;
        let rhs_ready = rhs.state == PhoneDeviceState::Ready;
        let lhs_runtime = runtimes.get(*lhs_idx).map(Vec::as_slice).unwrap_or(&[]);
        let rhs_runtime = runtimes.get(*rhs_idx).map(Vec::as_slice).unwrap_or(&[]);
        rhs_ready
            .cmp(&lhs_ready)
            .then_with(|| rhs_runtime.cmp(lhs_runtime))
            .then_with(|| crate::natural::compare(&lhs.name, &rhs.name))
            .then(Ordering::Equal)
    });
    Ok(phones.into_iter().map(|(device, _)| device).collect())
}

/// The real iPhones and iPads of a `devicectl list devices` listing.
/// Simulated entries and other platforms are skipped.
pub fn devicectl_devices(json: &[u8]) -> Result<Vec<PhoneDevice>, Unreadable> {
    de::parse_devicectl(json)
}

/// The capability names the CLI and MCP report, in a stable order, for the
/// `PhoneCapabilities` bit set (bit 0 boot .. bit 15 accessibility).
pub const CAPABILITY_NAMES: [&str; 16] = [
    "boot",
    "screenshot",
    "record",
    "log",
    "open-url",
    "pasteboard",
    "touch",
    "keyboard",
    "live",
    "buttons",
    "appearance",
    "location",
    "locale",
    "apps",
    "rotate",
    "ui",
];

pub fn capability_names(bits: u64) -> Vec<&'static str> {
    CAPABILITY_NAMES
        .iter()
        .enumerate()
        .filter(|(bit, _)| bits & (1 << bit) != 0)
        .map(|(_, name)| *name)
        .collect()
}
