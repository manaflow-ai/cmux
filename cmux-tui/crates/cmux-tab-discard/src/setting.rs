//! `browser.hibernation` and its companions as the rules read them. The app parses cmux.json
//! (BrowserHibernationSetting.swift, with its diagnostics) and passes the values here; what an
//! unset `browser.hibernation` means is decided here, by [`Setting::default`].

use serde::de::{self, Deserializer, Visitor};
use serde::{Deserialize, Serialize, Serializer};
use std::fmt;

/// When hidden pages are discarded.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Mode {
    /// Never, at any memory pressure.
    Off,
    /// After 30 minutes hidden (later for a tab the person keeps coming back to); earlier under
    /// memory pressure.
    Moderate,
    /// After 10 minutes hidden; every eligible hidden page under pressure.
    Aggressive,
    /// After this many minutes hidden.
    Minutes(f64),
}

impl Mode {
    /// Minutes hidden before a page is discarded; `None` when off.
    pub fn hidden_minutes(self) -> Option<f64> {
        match self {
            Mode::Off => None,
            Mode::Moderate => Some(30.0),
            Mode::Aggressive => Some(10.0),
            Mode::Minutes(minutes) => Some(minutes),
        }
    }
}

/// The JSON form is cmux.json's: `"off"`, `"moderate"`, `"aggressive"` or a number of minutes.
impl Serialize for Mode {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Mode::Off => serializer.serialize_str("off"),
            Mode::Moderate => serializer.serialize_str("moderate"),
            Mode::Aggressive => serializer.serialize_str("aggressive"),
            Mode::Minutes(minutes) => serializer.serialize_f64(*minutes),
        }
    }
}

impl<'de> Deserialize<'de> for Mode {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ModeVisitor;

        impl ModeVisitor {
            fn from_minutes<E: de::Error>(minutes: f64) -> Result<Mode, E> {
                if minutes > 0.0 && minutes.is_finite() {
                    Ok(Mode::Minutes(minutes))
                } else {
                    Err(de::Error::custom("hibernation minutes must be > 0"))
                }
            }
        }

        impl Visitor<'_> for ModeVisitor {
            type Value = Mode;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("\"off\", \"moderate\", \"aggressive\" or minutes")
            }

            fn visit_str<E: de::Error>(self, text: &str) -> Result<Mode, E> {
                match text {
                    "off" => Ok(Mode::Off),
                    "moderate" => Ok(Mode::Moderate),
                    "aggressive" => Ok(Mode::Aggressive),
                    other => Err(de::Error::custom(format!("unknown hibernation mode {other:?}"))),
                }
            }

            fn visit_i64<E: de::Error>(self, value: i64) -> Result<Mode, E> {
                Self::from_minutes(value as f64)
            }

            fn visit_u64<E: de::Error>(self, value: u64) -> Result<Mode, E> {
                Self::from_minutes(value as f64)
            }

            fn visit_f64<E: de::Error>(self, value: f64) -> Result<Mode, E> {
                Self::from_minutes(value)
            }
        }

        deserializer.deserialize_any(ModeVisitor)
    }
}

/// The settings the rules read. Every field is optional on the wire; a missing one is its default.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Setting {
    /// `browser.hibernation`. `None`: cmux.json does not set it.
    pub mode: Option<Mode>,
    /// `browser.hibernationExclusions`: `example.com` (and its subdomains) or `*.example.com`
    /// (subdomains only) never hibernate.
    pub exclusions: Vec<String>,
    /// `browser.hibernatePinnedTabs`: pinned tabs hibernate too (default false).
    pub includes_pinned_tabs: bool,
    /// `browser.freezeHiddenTabs`: seconds hidden before a page freezes; `None` never.
    pub freeze_seconds: Option<f64>,
    /// False: hidden pages only freeze and keep their state; none is discarded on its own (the
    /// macOS app's fallback when cmux.json does not set `browser.hibernation`). The person's
    /// Hibernate Tab still discards.
    pub discards_automatically: bool,
}

impl Default for Setting {
    fn default() -> Self {
        Setting {
            mode: None,
            exclusions: Vec::new(),
            includes_pinned_tabs: false,
            freeze_seconds: Some(30.0),
            discards_automatically: true,
        }
    }
}

fn ends_with_ascii_ignore_case(haystack: &str, suffix: &str) -> bool {
    haystack
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| haystack.get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}

fn matches_exclusion_ascii(host: &str, pattern: &str) -> bool {
    match pattern.strip_prefix('*') {
        Some(suffix) if suffix.starts_with('.') => ends_with_ascii_ignore_case(host, suffix),
        _ => {
            if host.eq_ignore_ascii_case(pattern) {
                return true;
            }
            host.len() > pattern.len()
                && host.as_bytes().get(host.len() - pattern.len() - 1) == Some(&b'.')
                && ends_with_ascii_ignore_case(host, pattern)
        }
    }
}

fn matches_exclusion_lower(host_lower: &str, pattern: &str) -> bool {
    let pattern_lower = pattern.to_lowercase();
    match pattern_lower.strip_prefix('*') {
        Some(suffix) if suffix.starts_with('.') => host_lower.ends_with(suffix),
        _ => {
            host_lower == pattern_lower
                || (host_lower.len() > pattern_lower.len()
                    && host_lower.as_bytes().get(host_lower.len() - pattern_lower.len() - 1)
                        == Some(&b'.')
                    && host_lower.ends_with(&pattern_lower))
        }
    }
}

impl Setting {
    /// The mode in force. An unset `browser.hibernation` is `moderate`: hidden tabs are discarded
    /// after 30 minutes hidden, sooner under memory pressure (Leo, 2026-11-14, "4 yes": hidden
    /// browser tabs discarded by default, kept when they play audio, hold an unsaved form or are
    /// pinned). Before, unset only froze them and never discarded one on its own.
    pub fn effective_mode(&self) -> Mode {
        self.mode.unwrap_or(Mode::Moderate)
    }

    pub fn is_enabled(&self) -> bool {
        self.effective_mode() != Mode::Off
    }

    /// True when `host` matches an exclusion.
    pub fn excludes(&self, host: Option<&str>) -> bool {
        let Some(host) = host.filter(|h| !h.is_empty()) else {
            return false;
        };
        if self.exclusions.is_empty() {
            return false;
        }
        let host_is_ascii = host.is_ascii();
        let mut host_lower: Option<String> = None;
        for pattern in &self.exclusions {
            if host_is_ascii && pattern.is_ascii() {
                if matches_exclusion_ascii(host, pattern) {
                    return true;
                }
            } else {
                let lowered = host_lower.get_or_insert_with(|| host.to_lowercase());
                if matches_exclusion_lower(lowered, pattern) {
                    return true;
                }
            }
        }
        false
    }
}
