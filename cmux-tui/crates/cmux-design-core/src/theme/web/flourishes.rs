//! The theme file's flourishes (ThemeFlourishes.swift): the accent glow, the tab close fade and
//! the art panes cycle through.

use crate::menu::color::ThemeRgb;
use serde::{Deserialize, Serialize};

/// `ThemeFlourishes.Glow` (ThemeFlourishes.swift 12-27).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Glow {
    pub dark: ThemeRgb,
    pub light: ThemeRgb,
    pub radius: f64,
    pub opacity: f64,
}

impl Glow {
    /// `Glow.color(dark:)`: the dark color in a dark theme, else the light one.
    pub fn color(&self, is_dark: bool) -> ThemeRgb {
        if is_dark { self.dark } else { self.light }
    }
}

/// `ThemeFlourishes.TabClose` (ThemeFlourishes.swift 31-48).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TabClose {
    #[serde(default)]
    pub from: Option<ThemeRgb>,
    #[serde(default)]
    pub to_dark: Option<ThemeRgb>,
    #[serde(default)]
    pub to_light: Option<ThemeRgb>,
}

impl TabClose {
    /// `TabClose.to(dark:)`.
    pub fn to(&self, is_dark: bool) -> Option<ThemeRgb> {
        if is_dark { self.to_dark } else { self.to_light }
    }

    /// `TabClose.isSet`: any of the three colors is set.
    pub fn is_set(&self) -> bool {
        self.from.is_some() || self.to_dark.is_some() || self.to_light.is_some()
    }
}

/// `ThemeFlourishes.paneArt(at:)` (ThemeFlourishes.swift 67-70): the art for the pane at `index`,
/// cycling (a negative index counts back from the end); `None` without art.
pub fn pane_art_index(count: usize, index: i64) -> Option<usize> {
    let count = i64::try_from(count).ok().filter(|&c| c > 0)?;
    usize::try_from(((index % count) + count) % count).ok()
}
