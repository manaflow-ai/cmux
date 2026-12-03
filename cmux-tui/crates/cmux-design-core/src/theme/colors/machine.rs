//! Machine and agent colours: CmuxNextDesign/MachineColor.swift, MachineColorOverrides.swift,
//! AgentPresenceColor.swift, AgentIdentityTone.swift and `GroupColor.ink(on:)`
//! (GroupColor+Theme.swift:110-113).

use crate::tokens::color::Rgb;
use crate::tokens::group::{GroupColor, GroupTheme, MINIMUM_TEXT_CONTRAST, swatch_rgb, theme_rgb};
use crate::tokens::themes::glass_text::fit_readable;
use crate::tokens::themes::swatch::{css_hex, is_swift_newline, is_swift_whitespace};
use cmux_theme_tokens::ThemeTokens;
use serde::Serialize;
use std::collections::BTreeMap;

/// `AgentPresenceColor.order` (AgentPresenceColor.swift:12).
pub const PRESENCE_ORDER: [GroupColor; 8] = [
    GroupColor::Red,
    GroupColor::Green,
    GroupColor::Yellow,
    GroupColor::Purple,
    GroupColor::Cyan,
    GroupColor::Orange,
    GroupColor::Pink,
    GroupColor::Blue,
];

/// `AgentPresenceColor.index(forKey:count:)` (AgentPresenceColor.swift:41-48): FNV-1a over the
/// key's Unicode scalars.
pub fn presence_index(key: &str, count: usize) -> usize {
    let mut hash: u32 = 2_166_136_261;
    for scalar in key.chars() {
        hash ^= scalar as u32;
        hash = hash.wrapping_mul(16_777_619);
    }
    (hash % count as u32) as usize
}

/// `AgentPresenceColor.rgb(of:tokens:)` (AgentPresenceColor.swift:25-27).
pub fn presence_rgb_of(color: GroupColor, tokens: &ThemeTokens) -> Rgb {
    let theme = GroupTheme::from(tokens);
    theme_rgb(color, &theme).unwrap_or_else(|| swatch_rgb(color, &theme))
}

/// The presence colour a key draws (`AgentPresenceColor(key:).rgb(tokens:)`).
pub fn presence_color(key: &str) -> GroupColor {
    // `presence_index` is below the count, so the fallback is never taken.
    PRESENCE_ORDER
        .get(presence_index(key, PRESENCE_ORDER.len()))
        .copied()
        .unwrap_or(GroupColor::Red)
}

/// `GroupColor.ink(on:)` (GroupColor+Theme.swift:110-113): `0x1F1F1F` unless white reads better.
pub fn ink_on(fill: Rgb) -> Rgb {
    let dark = Rgb::hex(0x1F1F1F);
    if fill.contrast(dark) >= fill.contrast(Rgb::WHITE) { dark } else { Rgb::WHITE }
}

/// A machine's picked colour (Swift `MachineColorOverrides.Pick`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Pick {
    Accent(GroupColor),
    Rgb(crate::tokens::color::Color),
}

impl Pick {
    /// `MachineColorOverrides.pick(_:)` (MachineColorOverrides.swift:36-40).
    pub fn parse(value: &str) -> Option<Pick> {
        if let Some(accent) = GroupColor::from_raw(value).filter(|c| PRESENCE_ORDER.contains(c)) {
            return Some(Pick::Accent(accent));
        }
        if value.chars().count() != 7 || !value.starts_with('#') {
            return None;
        }
        css_hex(value).map(|c| Pick::Rgb(c.into()))
    }
}

/// `MachineColor.key` (MachineColor.swift:18): trimmed of whitespace and newlines, lowercased.
pub fn machine_key(name: &str) -> String {
    name.trim_matches(|c| is_swift_whitespace(c) || is_swift_newline(c)).to_lowercase()
}

/// The machine colour settings (Swift `MachineColorOverrides`).
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MachineColorOverrides {
    pub picks: BTreeMap<String, Pick>,
}

impl MachineColorOverrides {
    /// `init(_ entries:)` (MachineColorOverrides.swift:25-31): by name order, the first entry
    /// for a key wins; empty keys and unreadable values drop.
    pub fn new(entries: &BTreeMap<String, String>) -> Self {
        let mut picks = BTreeMap::new();
        for (name, value) in entries {
            let key = machine_key(name);
            if key.is_empty() || picks.contains_key(&key) {
                continue;
            }
            if let Some(pick) = Pick::parse(value) {
                picks.insert(key, pick);
            }
        }
        MachineColorOverrides { picks }
    }

    /// `rgb(forKey:tokens:)` (MachineColorOverrides.swift:43-49).
    pub fn rgb(&self, key: &str, tokens: &ThemeTokens) -> Option<Rgb> {
        match self.picks.get(key)? {
            Pick::Accent(accent) => Some(presence_rgb_of(*accent, tokens)),
            Pick::Rgb(rgb) => Some((*rgb).into()),
        }
    }
}

/// `MachineColor.rgb(tokens:overrides:)` (MachineColor.swift:21-23).
pub fn machine_rgb(name: &str, tokens: &ThemeTokens, overrides: &MachineColorOverrides) -> Rgb {
    let key = machine_key(name);
    overrides.rgb(&key, tokens).unwrap_or_else(|| presence_rgb_of(presence_color(&key), tokens))
}

/// `MachineColor.textRGB(tokens:overrides:on:)` (MachineColor.swift:35-42).
pub fn machine_text_rgb(
    name: &str,
    tokens: &ThemeTokens,
    overrides: &MachineColorOverrides,
    grounds: &[Rgb],
) -> Rgb {
    let fitted = fit_readable(
        machine_rgb(name, tokens, overrides).with_alpha(1.0),
        grounds,
        MINIMUM_TEXT_CONTRAST,
    );
    let worst = |ink: Rgb| grounds.iter().map(|g| ink.contrast(*g)).fold(f64::INFINITY, f64::min);
    if worst(fitted) >= MINIMUM_TEXT_CONTRAST {
        return fitted;
    }
    [Rgb::WHITE, Rgb::BLACK]
        .into_iter()
        .fold(fitted, |best, pole| if worst(pole) > worst(best) { pole } else { best })
}

/// `MachineColor.rowGrounds(_:)` (MachineColor.swift:45-48).
pub fn row_grounds(tokens: &ThemeTokens) -> Vec<Rgb> {
    let row = tokens.window_background.with_alpha(1.0);
    vec![
        row,
        tokens.hover_fill.composited(row),
        tokens.selection_fill.composited(row),
        tokens.pressed_fill.composited(row),
    ]
}

/// The grounds `pickedCardTextColor` fits on (MachineColor.swift:72-77): the card over the
/// worst desktop, and the Reduce Transparency surface.
pub fn card_grounds(tokens: &ThemeTokens, lift: f64, minimum_opacity: f64) -> Vec<Rgb> {
    let card = super::card::CardMaterial::for_tokens(tokens, lift, minimum_opacity);
    let desktop = if tokens.is_dark { Rgb::WHITE } else { Rgb::BLACK };
    vec![card.tint().composited(desktop), tokens.opaque_overlay_fill(lift)]
}

/// `AgentIdentityTone.valid(_:)` (AgentIdentityTone.swift:8-10).
pub fn tone_valid(tone: Option<i64>) -> Option<i64> {
    tone.filter(|t| (0..5).contains(t))
}

/// `AgentIdentityTone.rgb(_:tokens:)` (AgentIdentityTone.swift:12-17).
pub fn tone_rgb(tone: Option<i64>, is_dark: bool, ansi: &[Rgb], text_primary: Rgb) -> Option<Rgb> {
    let tone = tone_valid(tone)?;
    let index = [2, 5, 3, 6, 13].get(usize::try_from(tone).ok()?).copied()?;
    let base = ansi.get(index)?;
    Some(base.mixed(text_primary, if is_dark { 0.28 } else { 0.42 }))
}
