//! One color scheme for light and one for dark (Leo, 2026-12-11: "when on light, the subset of
//! themes are light themes. when on dark, the subset of themes ins dark. so users can have a
//! specific light theme and a specific dark theme").
//!
//! `appearance.theme` holds the two slots as the pair Ghostty, the app's `ThemeResolver` and the
//! terminals already resolve: `light:<Light>,dark:<Dark>`. The resolved appearance (Interface theme
//! `appearance.mode`; `system` follows macOS live, `NSApp.effectiveAppearance`) picks the slot.
//!
//! - [`side_of_colors`]: a scheme is dark when its background is darker than its foreground (WCAG
//!   relative luminance), the rule `ThemeTokens`/`AppTheme` already use for `isDark`.
//! - [`builtin_side`]: every theme cmux ships (`Resources/ghostty/themes`), classified by that rule
//!   into `schemas/theme/theme-sides.json` (generated and checked by `theme_sides_tests.rs`; the
//!   Settings page's Color scheme picker reads the same table).
//! - [`Slots::from_spec`]: the migration. A single name goes into the slot its luminance says; the
//!   other slot gets the default ([`DEFAULT_LIGHT_THEME`], [`DEFAULT_DARK_THEME`]).
//! - [`placed`]: a write of one name to `appearance.theme` (the CLI, the palette, theme rotation,
//!   an older Settings page) edits that name's slot and keeps the other.

use std::collections::HashMap;
use std::sync::OnceLock;

use cmux_theme_tokens::{Appearance, DEFAULT_DARK_THEME, DEFAULT_LIGHT_THEME, Rgb, parse_color};

use crate::text::ThemeSpec;

/// The settings key whose value holds the two slots.
pub const THEME_KEY: &str = "appearance.theme";

/// Every shipped theme's side (`schemas/theme/theme-sides.json`).
pub static THEME_SIDES_JSON: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../../schemas/theme/theme-sides.json"));

/// Dark when the background is darker than the foreground.
pub fn side_of_colors(background: Rgb, foreground: Rgb) -> Appearance {
    if background.relative_luminance() < foreground.relative_luminance() {
        Appearance::Dark
    } else {
        Appearance::Light
    }
}

/// The side of a Ghostty theme file (`background = ` and `foreground = ` lines); None when it
/// names neither.
pub fn side_of_theme_file(text: &str) -> Option<Appearance> {
    let (mut background, mut foreground) = (None, None);
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else { continue };
        match key.trim() {
            "background" => background = parse_color(value).or(background),
            "foreground" => foreground = parse_color(value).or(foreground),
            _ => {}
        }
    }
    Some(side_of_colors(background?, foreground?))
}

fn table() -> &'static HashMap<String, Appearance> {
    static TABLE: OnceLock<HashMap<String, Appearance>> = OnceLock::new();
    TABLE.get_or_init(|| {
        let parsed: serde_json::Value =
            serde_json::from_str(&THEME_SIDES_JSON.inflate()).unwrap_or_default();
        let mut table = HashMap::new();
        for (side, appearance) in [("light", Appearance::Light), ("dark", Appearance::Dark)] {
            for name in parsed.get(side).and_then(|names| names.as_array()).into_iter().flatten() {
                if let Some(name) = name.as_str() {
                    table.insert(name.to_owned(), appearance);
                }
            }
        }
        table
    })
}

/// The side of a theme cmux ships; None for a name it does not ship (a user's own theme file).
pub fn builtin_side(name: &str) -> Option<Appearance> {
    table().get(name).copied()
}

/// The default scheme of a side.
pub fn default_for(side: Appearance) -> &'static str {
    match side {
        Appearance::Light => DEFAULT_LIGHT_THEME,
        Appearance::Dark => DEFAULT_DARK_THEME,
    }
}

/// The resolved appearance: `appearance.mode` `light` or `dark` wins; `system` (or anything
/// else, the row's default) follows macOS.
pub fn resolved_appearance(mode: &str, system_is_dark: bool) -> Appearance {
    match mode {
        "light" => Appearance::Light,
        "dark" => Appearance::Dark,
        _ if system_is_dark => Appearance::Dark,
        _ => Appearance::Light,
    }
}

/// The light and the dark scheme.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Slots {
    pub light: String,
    pub dark: String,
}

/// Whether `raw` is a light/dark pair rather than one name.
pub fn is_pair(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    lower.contains("light:") || lower.contains("dark:")
}

impl Slots {
    /// The slots a stored value means. A pair is its two halves (a missing half takes the
    /// other's, as Ghostty does). One name goes into the slot `side_of` gives it and the other
    /// slot gets that side's default; a name of no known side (a user's own theme) fills both, so
    /// what shows today keeps showing. None for a value `ThemeSpec` refuses.
    pub fn from_spec(raw: &str, side_of: impl Fn(&str) -> Option<Appearance>) -> Option<Slots> {
        let spec = ThemeSpec::parse(raw)?;
        if is_pair(raw) {
            return Some(Slots { light: spec.light, dark: spec.dark });
        }
        let name = spec.light;
        Some(match side_of(&name) {
            Some(Appearance::Dark) => Slots { light: DEFAULT_LIGHT_THEME.to_owned(), dark: name },
            Some(Appearance::Light) => Slots { light: name, dark: DEFAULT_DARK_THEME.to_owned() },
            None => Slots { light: name.clone(), dark: name },
        })
    }

    /// Both defaults (`appearance.theme` unset reads as the Ghostty config's theme; this is what a
    /// first pick keeps on the other side).
    pub fn defaults() -> Slots {
        Slots { light: DEFAULT_LIGHT_THEME.to_owned(), dark: DEFAULT_DARK_THEME.to_owned() }
    }

    /// The scheme in effect on `side`.
    pub fn get(&self, side: Appearance) -> &str {
        match side {
            Appearance::Light => &self.light,
            Appearance::Dark => &self.dark,
        }
    }

    /// These slots with `name` on `side`.
    pub fn with(mut self, side: Appearance, name: &str) -> Slots {
        match side {
            Appearance::Light => self.light = name.to_owned(),
            Appearance::Dark => self.dark = name.to_owned(),
        }
        self
    }

    /// The stored form, `light:<Light>,dark:<Dark>`.
    pub fn spec(&self) -> String {
        format!("light:{},dark:{}", self.light, self.dark)
    }
}

/// What a write of `value` to `appearance.theme` stores, given the value stored now. One name of a
/// known side goes into that side's slot of the current slots (migrated by [`Slots::from_spec`],
/// both defaults when unset) and the pair is stored; None (store `value` as written) for a pair, a
/// name of no known side, or a value that is not a theme spec.
pub fn placed(
    value: &str,
    current: Option<&str>,
    side_of: impl Fn(&str) -> Option<Appearance>,
) -> Option<String> {
    if is_pair(value) {
        return None;
    }
    let name = ThemeSpec::parse(value)?.light;
    let side = side_of(&name)?;
    let slots = current
        .and_then(|current| Slots::from_spec(current, &side_of))
        .unwrap_or_else(Slots::defaults);
    Some(slots.with(side, &name).spec())
}

/// The stored `appearance.theme` of a settings file root, nested or dotted.
pub fn stored(root: &serde_json::Value) -> Option<&str> {
    crate::value::value_at(root, &["appearance", "theme"])
        .or_else(|| root.get(THEME_KEY))
        .and_then(serde_json::Value::as_str)
}

/// The one-time migration of a stored single name to the two slots; None when `current` needs
/// none (unset, a pair, a name of no known side).
pub fn migrated(current: &str, side_of: impl Fn(&str) -> Option<Appearance>) -> Option<String> {
    if is_pair(current) {
        return None;
    }
    let name = ThemeSpec::parse(current)?.light;
    side_of(&name)?;
    Slots::from_spec(current, side_of).map(|slots| slots.spec())
}

#[cfg(test)]
#[path = "theme_sides_tests.rs"]
mod tests;
