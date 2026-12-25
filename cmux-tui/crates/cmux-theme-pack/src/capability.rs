//! What a pack may change. A pack names its capabilities in
//! `cmux-pack.json`; each value it sets belongs to one, and a value whose
//! capability the pack did not declare is dropped with a diagnostic. A pack
//! runs no code: the capabilities are the whole of what it can do.

use serde::Serialize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Capability {
    /// Look settings no other capability covers: accent, surfaces, glass,
    /// density, chrome style.
    Tokens,
    /// The terminal palette (`colors`, a `ghostty` block, `appearance.themeEdits`).
    Colors,
    /// Wallpapers, pane backgrounds and their tint, opacity and rotation,
    /// including pictures and videos shipped in the pack's `assets/`.
    Backgrounds,
    /// Animation speed and switches.
    Motion,
    /// Tab shape and tab metrics.
    Tabs,
    /// Terminal and chrome type.
    Fonts,
    /// Swappable pieces of the UI: theme slot variants and the sidebar's shape.
    Components,
}

impl Capability {
    pub const ALL: [Capability; 7] = [
        Capability::Tokens,
        Capability::Colors,
        Capability::Backgrounds,
        Capability::Motion,
        Capability::Tabs,
        Capability::Fonts,
        Capability::Components,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Capability::Tokens => "tokens",
            Capability::Colors => "colors",
            Capability::Backgrounds => "backgrounds",
            Capability::Motion => "motion",
            Capability::Tabs => "tabs",
            Capability::Fonts => "fonts",
            Capability::Components => "components",
        }
    }

    pub fn parse(name: &str) -> Option<Capability> {
        match name {
            "tokens" => Some(Capability::Tokens),
            "colors" => Some(Capability::Colors),
            "backgrounds" => Some(Capability::Backgrounds),
            "motion" => Some(Capability::Motion),
            "tabs" => Some(Capability::Tabs),
            "fonts" => Some(Capability::Fonts),
            "components" => Some(Capability::Components),
            _ => None,
        }
    }

    /// The capability a look setting (dotted key) belongs to.
    pub fn of_key(key: &str) -> Capability {
        let under = |s: &str, root: &str| {
            s.strip_prefix(root).is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
        };
        match key.as_bytes().first().copied() {
            Some(b'c') if under(key, "colors") => Capability::Colors,
            Some(b'g') if under(key, "ghostty") => Capability::Colors,
            Some(b's') if under(key, "slots") || key.starts_with("sidebar.") => {
                Capability::Components
            }
            Some(b'u') => {
                if let Some(rest) = key.strip_prefix("ui.") {
                    if rest.starts_with("reducedBackgrounds") {
                        Capability::Backgrounds
                    } else if rest.starts_with("animation")
                        || rest.starts_with("paneAnimations")
                        || rest.starts_with("calm")
                    {
                        Capability::Motion
                    } else {
                        Capability::Tokens
                    }
                } else {
                    Capability::Tokens
                }
            }
            Some(b't') => {
                if let Some(rest) = key.strip_prefix("terminal.")
                    && (rest.starts_with("fontFamily") || rest.starts_with("fontSize"))
                {
                    Capability::Fonts
                } else {
                    Capability::Tokens
                }
            }
            Some(b'a') => {
                if let Some(rest) = key.strip_prefix("appearance.") {
                    if under(rest, "themeEdits") {
                        Capability::Colors
                    } else if rest.starts_with("background")
                        || rest.starts_with("paneBackgrounds")
                        || rest.starts_with("wallpaper")
                    {
                        Capability::Backgrounds
                    } else if rest.starts_with("tabShape") || rest.starts_with("metrics.tab") {
                        Capability::Tabs
                    } else if rest.starts_with("font") || rest.starts_with("metrics.chromeFont") {
                        Capability::Fonts
                    } else {
                        Capability::Tokens
                    }
                } else {
                    Capability::Tokens
                }
            }
            _ => Capability::Tokens,
        }
    }
}

#[cfg(test)]
#[path = "capability_tests.rs"]
mod tests;
