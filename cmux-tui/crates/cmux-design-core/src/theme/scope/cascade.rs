//! The appearance cascade: CmuxNextDesign/AppearanceCascade.swift, AppearanceProperty.swift,
//! CmuxNextDesignTokens/AppearanceLevel.swift and PaneTint.swift.

use crate::tokens::themes::swatch::{is_swift_newline, is_swift_whitespace};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The level a value is set at, least specific first (Swift `AppearanceLevel`, `Int` raw values).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AppearanceLevel {
    App,
    Window,
    Workspace,
    Rule,
    Pane,
    Tab,
}

impl AppearanceLevel {
    /// Swift `allCases`, in order.
    pub const ALL: [AppearanceLevel; 6] = [
        AppearanceLevel::App,
        AppearanceLevel::Window,
        AppearanceLevel::Workspace,
        AppearanceLevel::Rule,
        AppearanceLevel::Pane,
        AppearanceLevel::Tab,
    ];

    /// The stored name (Swift `name`).
    pub fn name(self) -> &'static str {
        match self {
            AppearanceLevel::App => "app",
            AppearanceLevel::Window => "window",
            AppearanceLevel::Workspace => "workspace",
            AppearanceLevel::Rule => "rule",
            AppearanceLevel::Pane => "pane",
            AppearanceLevel::Tab => "tab",
        }
    }

    /// Swift `init?(name:)`.
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|l| l.name() == name)
    }
}

/// A property the cascade carries (Swift `AppearanceProperty`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AppearanceProperty {
    Theme,
    Background,
    Tint,
    Opacity,
    Blur,
    FontSize,
    CursorStyle,
}

/// `AppearanceProperty.cursorStyles` (AppearanceProperty.swift:35).
pub const CURSOR_STYLES: [&str; 4] = ["block", "bar", "underline", "block_hollow"];
/// `AppearanceProperty.materials` (AppearanceProperty.swift:37).
pub const MATERIALS: [&str; 4] = ["frosted", "glass", "glassClear", "none"];
/// `WindowBackdrop.maximumWorkspaceTint` (WindowBackdrop.swift:73).
pub const MAXIMUM_WORKSPACE_TINT: f64 = 1.0;

impl AppearanceProperty {
    /// Swift `allCases`, in order.
    pub const ALL: [AppearanceProperty; 7] = [
        AppearanceProperty::Theme,
        AppearanceProperty::Background,
        AppearanceProperty::Tint,
        AppearanceProperty::Opacity,
        AppearanceProperty::Blur,
        AppearanceProperty::FontSize,
        AppearanceProperty::CursorStyle,
    ];

    /// The levels that may set it, least specific first (AppearanceProperty.swift:23-31).
    pub fn levels(self) -> Vec<AppearanceLevel> {
        use AppearanceLevel::*;
        match self {
            AppearanceProperty::Theme => AppearanceLevel::ALL.to_vec(),
            AppearanceProperty::Background => vec![App, Window, Workspace, Rule, Pane],
            AppearanceProperty::Tint => vec![Window, Workspace, Rule, Pane, Tab],
            AppearanceProperty::Opacity => vec![App, Window, Workspace, Pane],
            AppearanceProperty::Blur => vec![App, Window],
            AppearanceProperty::FontSize | AppearanceProperty::CursorStyle => {
                vec![App, Workspace, Rule, Pane, Tab]
            }
        }
    }

    /// Whether `value` is one the property takes (AppearanceProperty.swift:40-57).
    ///
    /// `backdrop_ids` are the bundled art and shader ids (`BackdropArt(id:)`,
    /// `BackdropShader(id:)`), which the app's catalog owns; the other selection forms are
    /// checked here.
    pub fn accepts(self, value: &str, backdrop_ids: &[String]) -> bool {
        match self {
            AppearanceProperty::Theme => {
                !value.trim_matches(is_swift_whitespace).is_empty()
                    && !value.chars().any(is_swift_newline)
            }
            AppearanceProperty::Background => {
                value == "none" || value == "daily" || backdrop_selection_id(value, backdrop_ids)
            }
            AppearanceProperty::Tint => PaneTint::parse(value).is_some(),
            AppearanceProperty::Opacity => swift_double(value)
                .is_some_and(|v| v.is_finite() && (0.0..=MAXIMUM_WORKSPACE_TINT).contains(&v)),
            AppearanceProperty::Blur => MATERIALS.contains(&value),
            AppearanceProperty::FontSize => {
                swift_double(value).is_some_and(|v| v.is_finite() && (6.0..=72.0).contains(&v))
            }
            AppearanceProperty::CursorStyle => CURSOR_STYLES.contains(&value),
        }
    }
}

/// Swift `Double(String)`: the whole text as a decimal number (no surrounding spaces).
fn swift_double(text: &str) -> Option<f64> {
    if text.is_empty()
        || text.starts_with(char::is_whitespace)
        || text.ends_with(char::is_whitespace)
    {
        return None;
    }
    text.parse::<f64>().ok()
}

/// `BackdropSelection.desktopID` (BackdropSelection.swift:42).
pub const DESKTOP_ID: &str = "desktop";
/// `BackdropSelection.livePrefix` (BackdropSelection.swift:33).
pub const LIVE_PREFIX: &str = "live:";

/// Whether `BackdropSelection(id:)` decodes `id` (BackdropSelection.swift:293-315), with the
/// art and shader catalog given as `backdrop_ids`.
pub fn backdrop_selection_id(id: &str, backdrop_ids: &[String]) -> bool {
    if backdrop_ids.iter().any(|known| known == id) || id == DESKTOP_ID {
        return true;
    }
    if let Some(path) = id.strip_prefix("system:") {
        return path.starts_with('/');
    }
    if let Some(slug) = id.strip_prefix(LIVE_PREFIX) {
        return !slug.is_empty() && !slug.chars().any(char::is_whitespace);
    }
    if let Some(path) = id.strip_prefix("file:") {
        return path.starts_with('/');
    }
    false
}

/// A resolved value and the level that set it (Swift `AppearanceCascade.Resolved`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Resolved {
    pub value: String,
    pub source: AppearanceLevel,
}

/// The values set at each level (Swift `AppearanceCascade`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppearanceCascade {
    #[serde(default)]
    pub layers: BTreeMap<AppearanceLevel, BTreeMap<AppearanceProperty, String>>,
}

impl AppearanceCascade {
    /// The most specific level's value (AppearanceCascade.swift:32-34).
    pub fn resolved(&self, property: AppearanceProperty) -> Option<Resolved> {
        self.resolve(property, AppearanceLevel::ALL.iter().rev().copied())
    }

    /// The value the levels above `level` give (AppearanceCascade.swift:37-39).
    pub fn inherited(
        &self,
        property: AppearanceProperty,
        below: AppearanceLevel,
    ) -> Option<Resolved> {
        self.resolve(property, AppearanceLevel::ALL.iter().rev().copied().filter(|l| *l < below))
    }

    /// Sets a value (AppearanceCascade.swift:42-44).
    pub fn set(&mut self, property: AppearanceProperty, value: String, level: AppearanceLevel) {
        self.layers.entry(level).or_default().insert(property, value);
    }

    /// Clears a value (AppearanceCascade.swift:47-49). The level's empty table stays, as Swift's.
    pub fn reset(&mut self, property: AppearanceProperty, level: AppearanceLevel) {
        if let Some(layer) = self.layers.get_mut(&level) {
            layer.remove(&property);
        }
    }

    fn resolve(
        &self,
        property: AppearanceProperty,
        levels: impl Iterator<Item = AppearanceLevel>,
    ) -> Option<Resolved> {
        for level in levels {
            if let Some(value) = self.layers.get(&level).and_then(|l| l.get(&property)) {
                return Some(Resolved { value: value.clone(), source: level });
            }
        }
        None
    }
}

/// A pane's tint colour (CmuxNextDesignTokens/PaneTint.swift).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PaneTint {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
    pub id: String,
}

/// `PaneTint.named` (PaneTint.swift:19-23).
pub const PANE_TINT_NAMED: [(&str, (f64, f64, f64)); 9] = [
    ("red", (1.0, 0.271, 0.227)),
    ("orange", (1.0, 0.624, 0.039)),
    ("yellow", (1.0, 0.839, 0.039)),
    ("green", (0.188, 0.820, 0.345)),
    ("teal", (0.251, 0.784, 0.878)),
    ("blue", (0.039, 0.518, 1.0)),
    ("purple", (0.749, 0.353, 0.949)),
    ("pink", (1.0, 0.216, 0.373)),
    ("gray", (0.596, 0.596, 0.616)),
];

impl PaneTint {
    /// Swift `PaneTint.init?(_:)` (PaneTint.swift:28-40): a name, else `#RRGGBB`.
    pub fn parse(text: &str) -> Option<PaneTint> {
        let trimmed = text.trim_matches(is_swift_whitespace);
        let lower = trimmed.to_lowercase();
        if let Some((name, (r, g, b))) = PANE_TINT_NAMED.iter().find(|(n, _)| *n == lower) {
            return Some(PaneTint { red: *r, green: *g, blue: *b, id: (*name).to_string() });
        }
        let digits = trimmed.strip_prefix('#')?;
        if trimmed.chars().count() != 7 {
            return None;
        }
        let value = swift_u32_hex(digits)?;
        Some(PaneTint {
            red: f64::from((value >> 16) & 0xFF) / 255.0,
            green: f64::from((value >> 8) & 0xFF) / 255.0,
            blue: f64::from(value & 0xFF) / 255.0,
            id: format!("#{}", digits.to_uppercase()),
        })
    }
}

/// Swift `UInt32(_:radix: 16)`: an optional `+` or `-` sign, then hex digits; a minus only
/// reads zero.
fn swift_u32_hex(text: &str) -> Option<u32> {
    let (negative, digits) = if let Some(rest) = text.strip_prefix('+') {
        (false, rest)
    } else if let Some(rest) = text.strip_prefix('-') {
        (true, rest)
    } else {
        (false, text)
    };
    if digits.is_empty() || !digits.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let value = u32::from_str_radix(digits, 16).ok()?;
    if negative && value != 0 {
        return None;
    }
    Some(value)
}
